import AppKit
import Foundation
import RecorderCore

struct RecordingSession: Sendable {
    static let movieFragmentIntervalSeconds = 10

    let packageURL: URL
    let deviceRecordingURL: URL
    let cameraRecordingURL: URL
    let microphoneRecordingURL: URL
    let pointerEventsURL: URL
    let recoveryManifestURL: URL
    let recordingDiagnosticsURL: URL

    init(packageURL: URL) {
        self.packageURL = packageURL
        let mediaURL = packageURL.appendingPathComponent("media", isDirectory: true)
        let eventsURL = packageURL.appendingPathComponent("events", isDirectory: true)
        let recoveryURL = packageURL.appendingPathComponent("recovery", isDirectory: true)
        deviceRecordingURL = mediaURL.appendingPathComponent("device-0001.mov")
        cameraRecordingURL = mediaURL.appendingPathComponent("camera-0001.mov")
        microphoneRecordingURL = mediaURL.appendingPathComponent("microphone.m4a")
        pointerEventsURL = eventsURL.appendingPathComponent("pointer.jsonl")
        recoveryManifestURL = recoveryURL.appendingPathComponent("manifest.json")
        recordingDiagnosticsURL = recoveryURL.appendingPathComponent(
            "recording-performance.jsonl"
        )
    }

    func recordingURL(relativePath: String) -> URL {
        packageURL.appendingPathComponent(relativePath)
    }
}

/// One project-owned copy created from the persistent user asset library.
/// The value is kept until the matching timeline command commits so a failed
/// command can remove exactly the file created for that attempt.
struct ImportedProjectOverlayAsset: Equatable, Sendable {
    let relativePath: String
    let url: URL
}

enum ProjectAssetTransferError: LocalizedError, Equatable, Sendable {
    case unavailableProject
    case invalidImportedAsset

    var errorDescription: String? {
        switch self {
        case .unavailableProject:
            return appLocalized("请先打开一个可编辑项目。")
        case .invalidImportedAsset:
            return appLocalized("项目素材的回滚路径无效。")
        }
    }
}

/// Heavy library-to-project copies never run on MainActor. Regular file-panel
/// and pasteboard imports intentionally keep their existing synchronous API;
/// only the persistent library uses this transaction boundary.
struct EditorProjectAssetTransfer: Sendable {
    private let session: RecordingSession?

    init(session: RecordingSession?) {
        self.session = session
    }

    func importOverlayAsset(
        from sourceURL: URL
    ) async throws -> ImportedProjectOverlayAsset {
        guard let session else {
            throw ProjectAssetTransferError.unavailableProject
        }
        return try await Task.detached(priority: .userInitiated) {
            let imported = try ProjectStore.importOverlayImage(
                from: sourceURL,
                session: session
            )
            return ImportedProjectOverlayAsset(
                relativePath: imported.relativePath,
                url: imported.url
            )
        }.value
    }

    func discard(_ imported: ImportedProjectOverlayAsset) async throws {
        guard let session else {
            throw ProjectAssetTransferError.unavailableProject
        }
        try await Task.detached(priority: .utility) {
            try ProjectStore.discardImportedOverlayAsset(
                imported,
                session: session
            )
        }.value
    }

    func importBackgroundAsset(from sourceURL: URL, isVideo: Bool) async throws -> ImportedProjectOverlayAsset {
        guard let session else { throw ProjectAssetTransferError.unavailableProject }
        return try await Task.detached(priority: .userInitiated) {
            let imported = isVideo
                ? try ProjectStore.importBackgroundVideo(from: sourceURL, session: session)
                : try ProjectStore.importWallpaper(from: sourceURL, session: session)
            return ImportedProjectOverlayAsset(relativePath: imported.relativePath, url: imported.url)
        }.value
    }
}

enum ProjectStore {
    static var defaults: UserDefaults {
        // Only the installed builds share the project folder and recent paths.
        // A test host opening a temporary bundle must not prune that list.
        guard AppIdentity.isApplication else { return .standard }
        return UserDefaults(suiteName: "cn.laogou.dogsc") ?? .standard
    }

    static func resetSavedProjectsFolder() {
        defaults.removeObject(forKey: projectsFolderDefaultsKey)
    }

    static func createSession(
        preferredTitle: String? = nil,
        createdAt: Date = Date()
    ) throws -> RecordingSession {
        let projectsFolder = workingProjectsFolder

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd-HH-mm-ss"
        let fallbackName = "录屏-\(formatter.string(from: createdAt))"
        let baseName = sanitizedPackageBaseName(preferredTitle) ?? fallbackName
        var packageURL = projectsFolder
            .appendingPathComponent("\(baseName).dogscproject", isDirectory: true)
        var suffix = 2
        while FileManager.default.fileExists(atPath: packageURL.path) {
            packageURL = projectsFolder
                .appendingPathComponent("\(baseName)-\(suffix).dogscproject", isDirectory: true)
            suffix += 1
        }
        let mediaURL = packageURL.appendingPathComponent("media", isDirectory: true)
        let eventsURL = packageURL.appendingPathComponent("events", isDirectory: true)
        let recoveryURL = packageURL.appendingPathComponent("recovery", isDirectory: true)

        try FileManager.default.createDirectory(at: mediaURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: eventsURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: recoveryURL, withIntermediateDirectories: true)

        return RecordingSession(packageURL: packageURL)
    }

    /// User-configurable destination for saved projects. When unset, the
    /// default is 影片/DogSC/项目.
    static let projectsFolderDefaultsKey = "cn.laogou.dogsc.projects-folder"

    static var savedProjectsFolder: URL {
        if let customPath = defaults.string(forKey: projectsFolderDefaultsKey),
           !customPath.isEmpty,
           FileManager.default.fileExists(atPath: customPath) {
            return URL(fileURLWithPath: customPath, isDirectory: true)
        }
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return movies
            .appendingPathComponent("DogSC", isDirectory: true)
            .appendingPathComponent("项目", isDirectory: true)
    }

    static func setSavedProjectsFolder(_ url: URL) throws {
        let folder = url.standardizedFileURL
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true
        )
        defaults.set(folder.path, forKey: projectsFolderDefaultsKey)
    }

    /// Fresh recordings are first finalized in the private recovery area and
    /// are then archived here before the editor opens. Automatic archival must
    /// never replace an existing project merely because two titles match.
    static func automaticSaveDestination(
        for project: RecorderProject,
        session: RecordingSession
    ) throws -> URL {
        let folder = savedProjectsFolder
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true
        )

        let authoredTitle = project.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackTitle = session.packageURL.deletingPathExtension().lastPathComponent
        let preferredTitle = authoredTitle.isEmpty || authoredTitle == "未命名录制"
            ? fallbackTitle
            : authoredTitle
        let invalid = CharacterSet(charactersIn: "/:")
        let sanitized = preferredTitle
            .components(separatedBy: invalid)
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = sanitized.isEmpty ? fallbackTitle : sanitized

        var destination = folder.appendingPathComponent(
            "\(baseName).dogscproject",
            isDirectory: true
        )
        var suffix = 2
        while FileManager.default.fileExists(atPath: destination.path) {
            destination = folder.appendingPathComponent(
                "\(baseName)-\(suffix).dogscproject",
                isDirectory: true
            )
            suffix += 1
        }
        return destination
    }

    static func moveSession(_ session: RecordingSession, to destinationURL: URL,
                            replacingExisting: Bool = false,
                            cache: PreparedVideoVault? = .application) throws -> RecordingSession {
        let destination = destinationURL.pathExtension == "dogscproject"
            ? destinationURL
            : destinationURL.appendingPathExtension("dogscproject")
        let fm = FileManager.default
        let source = session.packageURL.standardizedFileURL.resolvingSymlinksInPath()
        guard try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw CocoaError(.fileReadUnknown)
        }
        let target = destination.standardizedFileURL.resolvingSymlinksInPath()
        guard !ExportFileTransaction.collides(outputURL: target, inputURLs: [source]) else { return session }
        let exists = fm.fileExists(atPath: target.path)
        // Automatic archiving and title edits pick a free name before the
        // asynchronous save. A different project can claim it in the interim.
        guard !exists || replacingExisting else { throw CocoaError(.fileWriteFileExists) }
        // Reject both directions before creating folders or moving anything
        // to the Trash, including paths reached through aliases.
        var relationship: FileManager.URLRelationship = .other
        if exists {
            try fm.getRelationship(&relationship, ofDirectoryAt: target, toItemAt: source)
        }
        guard relationship != .contains, !target.path.hasPrefix(source.path + "/") else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let parent = target.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        try fm.getRelationship(&relationship, ofDirectoryAt: source, toItemAt: parent)
        guard relationship == .other else { throw CocoaError(.fileWriteInvalidFileName) }

        // A title edit keeps this exact directory and its media. Rebind the
        // cache before background maintenance can discard the old name.
        if !exists, source.deletingLastPathComponent().path == parent.path,
           let cache, let owner = PreparedVideoOwner(source) {
            try cache.renamePackage(owner, to: destination) {
                try fm.moveItem(at: session.packageURL, to: destination)
            }
            return RecordingSession(packageURL: destination)
        }

        let priorOwners = [PreparedVideoOwner(source), PreparedVideoOwner(target)].compactMap { $0 }
        var trashed: NSURL?
        if exists { try fm.trashItem(at: destination, resultingItemURL: &trashed) }
        do {
            try fm.moveItem(at: session.packageURL, to: destination)
        } catch {
            if let trashed, !fm.fileExists(atPath: destination.path) {
                try fm.moveItem(at: trashed as URL, to: destination)
            }
            throw error
        }
        // Only a committed move invalidates the old paths. A failed
        // replacement can restore the original package and its cache.
        for owner in priorOwners { try? cache?.remove(owner) }
        return RecordingSession(packageURL: destination)
    }

    static func isWorkingProject(_ packageURL: URL) -> Bool {
        packageURL.standardizedFileURL.path.hasPrefix(
            workingProjectsFolder.standardizedFileURL.path + "/"
        )
    }


    /// Builds one revision in a private file beside project.json. The caller
    /// decides whether that revision is still current before publishing it.
    static func stageProject(_ project: RecorderProject, session: RecordingSession) throws -> URL {
        try ProjectValidator.validate(project)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(project)
        let stagedURL = session.packageURL.appendingPathComponent(
            ".project-save-\(UUID().uuidString).json.tmp"
        )
        // `stagedURL` is a private per-save temp file published atomically by
        // `commitStagedProject` via `replaceItemAt`, so a second `.atomic` temp
        // rename here is redundant I/O.
        try data.write(to: stagedURL)
        return stagedURL
    }

    static func commitStagedProject(
        at stagedURL: URL,
        session: RecordingSession,
        assumeExistingIsValid: Bool = false
    ) throws {
        let fm = FileManager.default
        let destination = session.packageURL.appendingPathComponent("project.json")
        if fm.fileExists(atPath: destination.path) {
            // Opening, explicit save and window close can submit identical
            // snapshots. Rotating those would erase the last distinct backup
            // and make an untouched project look recently modified.
            if fm.contentsEqual(atPath: stagedURL.path, andPath: destination.path) {
                discardStagedProject(at: stagedURL)
                return
            }
            let previousURL = session.packageURL.appendingPathComponent(
                "project.previous.json"
            )
            if assumeExistingIsValid {
                // This epoch already committed the current project.json, so rotate
                // it into project.previous.json via an atomic CoW copy without
                // re-reading, JSON-decoding, and re-validating on every autosave.
                let previousTemp = session.packageURL.appendingPathComponent(
                    ".project-previous-\(UUID().uuidString).json.tmp"
                )
                defer { try? fm.removeItem(at: previousTemp) }
                if (try? fm.copyItem(at: destination, to: previousTemp)) != nil {
                    if fm.fileExists(atPath: previousURL.path) {
                        _ = try? fm.replaceItemAt(
                            previousURL,
                            withItemAt: previousTemp,
                            backupItemName: nil,
                            options: .usingNewMetadataOnly
                        )
                    } else {
                        try? fm.moveItem(at: previousTemp, to: previousURL)
                    }
                }
            } else if let currentData = try? Data(contentsOf: destination),
                      (try? decodeProjectData(currentData)) != nil {
                // First commit of an epoch: preserve one known-good revision before
                // publishing the next one so a corrupt/truncated primary never
                // replaces an older valid recovery snapshot.
                try currentData.write(to: previousURL, options: .atomic)
            }
            _ = try fm.replaceItemAt(
                destination,
                withItemAt: stagedURL,
                backupItemName: nil,
                options: .usingNewMetadataOnly
            )
        } else {
            try fm.moveItem(at: stagedURL, to: destination)
        }
    }

    static func discardStagedProject(at stagedURL: URL) {
        try? FileManager.default.removeItem(at: stagedURL)
    }


    static func importWallpaper(from sourceURL: URL, session: RecordingSession) throws -> (relativePath: String, url: URL) {
        try importImageAsset(
            from: sourceURL,
            prefix: "wallpaper",
            session: session
        )
    }

    static func importBackgroundVideo(
        from sourceURL: URL,
        session: RecordingSession
    ) throws -> (relativePath: String, url: URL) {
        try importImageAsset(
            from: sourceURL,
            prefix: "background-video",
            session: session
        )
    }

    /// Use only the existing package and its own assets folder. A deleted or
    /// relocated project must not be recreated by a late artwork commit.
    static func destinationForArtwork(_ path: String, in package: URL) throws -> URL {
        let root = package.standardizedFileURL.resolvingSymlinksInPath()
        let folder = root.appendingPathComponent("assets", isDirectory: true)
        let fm = FileManager.default
        guard path == "assets/" + (path as NSString).lastPathComponent,
              fm.fileExists(atPath: root.path),
              folder.resolvingSymlinksInPath().path == folder.path
        else { throw CocoaError(.fileWriteInvalidFileName) }
        if !fm.fileExists(atPath: folder.path) {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        return root.appendingPathComponent(path)
    }

    static func importOverlayImage(
        from sourceURL: URL,
        session: RecordingSession
    ) throws -> (relativePath: String, url: URL) {
        try importImageAsset(from: sourceURL, prefix: "overlay", session: session)
    }

    static func importOverlayImage(
        data: Data,
        fileExtension: String,
        session: RecordingSession
    ) throws -> (relativePath: String, url: URL) {
        let assetsURL = session.packageURL.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assetsURL, withIntermediateDirectories: true)
        let safeExtension = fileExtension.lowercased() == "jpg" ? "jpg" : "png"
        let filename = "overlay-\(UUID().uuidString).\(safeExtension)"
        let destinationURL = assetsURL.appendingPathComponent(filename)
        try data.write(to: destinationURL, options: .atomic)
        return ("assets/\(filename)", destinationURL)
    }

    static func discardImportedOverlayAsset(
        _ imported: ImportedProjectOverlayAsset,
        session: RecordingSession
    ) throws {
        let assetsURL = session.packageURL
            .appendingPathComponent("assets", isDirectory: true)
            .standardizedFileURL
        let destinationURL = session.packageURL
            .appendingPathComponent(imported.relativePath)
            .standardizedFileURL
        let components = imported.relativePath.split(separator: "/")
        guard !imported.relativePath.hasPrefix("/"),
              components.count == 2,
              components.first == "assets",
              destinationURL.deletingLastPathComponent() == assetsURL,
              destinationURL == imported.url.standardizedFileURL else {
            throw ProjectAssetTransferError.invalidImportedAsset
        }
        guard FileManager.default.fileExists(atPath: destinationURL.path) else {
            return
        }
        try FileManager.default.removeItem(at: destinationURL)
    }

    private static func importImageAsset(
        from sourceURL: URL,
        prefix: String,
        session: RecordingSession
    ) throws -> (relativePath: String, url: URL) {
        let assetsURL = session.packageURL.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assetsURL, withIntermediateDirectories: true)
        let fileExtension = sourceURL.pathExtension.isEmpty
            ? "png"
            : sourceURL.pathExtension.lowercased()
        let filename = "\(prefix)-\(UUID().uuidString).\(fileExtension)"
        let destinationURL = assetsURL.appendingPathComponent(filename)
        try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
        return ("assets/\(filename)", destinationURL)
    }

    static func resolve(relativePath: String?, session: RecordingSession) -> URL? {
        guard let relativePath, !relativePath.isEmpty else { return nil }
        guard !relativePath.hasPrefix("/"),
              !relativePath.split(separator: "/").contains("..") else {
            return nil
        }

        let packageURL = session.packageURL.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = packageURL
            .appendingPathComponent(relativePath)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let packagePrefix = packageURL.path.hasSuffix("/")
            ? packageURL.path
            : packageURL.path + "/"
        guard candidate.path.hasPrefix(packagePrefix) else { return nil }
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    /// Imported references may deliberately point outside the package. Keep
    /// the strict package-relative resolver above unchanged for legacy uses.
    static func resolveMediaPath(_ path: String, session: RecordingSession) -> URL? {
        if path.hasPrefix("/") {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            return FileManager.default.isReadableFile(atPath: url.path) ? url : nil
        }
        return resolve(relativePath: path, session: session)
    }

    /// Repairs stale package-relative declarations without ever consulting an
    /// external directory. A relocation is accepted only when exactly one
    /// regular file with the same basename exists below the allowed package
    /// folders; ambiguous matches remain unresolved for explicit user action.
    static func relocatedRelativePath(
        for stalePath: String,
        session: RecordingSession,
        allowedDirectories: [String]
    ) -> String? {
        if resolve(relativePath: stalePath, session: session) != nil {
            return stalePath
        }
        let filename = URL(fileURLWithPath: stalePath).lastPathComponent
        guard !filename.isEmpty, filename != ".", filename != ".." else { return nil }
        let fileManager = FileManager.default
        let packageURL = session.packageURL.standardizedFileURL
        let packagePrefix = packageURL.path + "/"
        var matches = Set<String>()

        for directory in allowedDirectories where !directory.isEmpty {
            guard !directory.contains("/"), directory != ".", directory != ".." else {
                continue
            }
            let root = packageURL.appendingPathComponent(directory, isDirectory: true)
            guard let enumerator = fileManager.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }
            for case let candidate as URL in enumerator where candidate.lastPathComponent == filename {
                let values = try? candidate.resourceValues(
                    forKeys: [.isRegularFileKey, .isSymbolicLinkKey]
                )
                guard values?.isRegularFile == true,
                      values?.isSymbolicLink != true else { continue }
                let standardized = candidate.standardizedFileURL
                guard standardized.path.hasPrefix(packagePrefix) else { continue }
                matches.insert(String(standardized.path.dropFirst(packagePrefix.count)))
                if matches.count > 1 { return nil }
            }
        }
        return matches.first
    }

    /// Collects the media of imported recordings that the project no longer
    /// references.
    ///
    /// Removing a recording only edits the model, because undo (and redo)
    /// must be able to bring its files back. Opening a package is the first
    /// moment at which no edit history can reach those files again, so the
    /// collection happens here rather than on save or on removal.
    ///
    /// Membership is decided on the encoded project, not on a hand-written
    /// list of path fields: an import also relocates wallpapers, stickers,
    /// audio and inserted videos into its directory, and a forgotten field
    /// would delete media that is still on the timeline.
    @discardableResult
    static func collectUnusedImportedSources(
        project: RecorderProject,
        session: RecordingSession
    ) -> Int {
        let fm = FileManager.default
        let package = session.packageURL.standardizedFileURL.resolvingSymlinksInPath()
        let root = package.appendingPathComponent("Sources", isDirectory: true)
        guard root.resolvingSymlinksInPath().path == root.path,
              let names = try? fm.contentsOfDirectory(atPath: root.path), !names.isEmpty,
              let packageFiles = try? fm.contentsOfDirectory(atPath: package.path) else { return 0 }

        // A rolling snapshot (or a pre-migration copy) can still be opened
        // after this visit. Preserve its imported files for as long as it exists.
        let snapshots = packageFiles.filter {
            $0 == "project.previous.json" || ($0.hasPrefix("project-v") && $0.hasSuffix("-before-migration.json"))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(project), let current = String(data: data, encoding: .utf8) else { return 0 }
        var references = [current.lowercased()]
        for name in snapshots {
            guard let data = try? Data(contentsOf: package.appendingPathComponent(name)),
                  let json = try? JSONSerialization.jsonObject(with: data),
                  JSONSerialization.isValidJSONObject(json),
                  let normalized = try? JSONSerialization.data(withJSONObject: json, options: [.withoutEscapingSlashes]),
                  let text = String(data: normalized, encoding: .utf8) else { return 0 }
            references.append(text.lowercased())
        }
        var collected = 0
        for name in names {
            // `.import-*` is a staging directory an interrupted import left
            // behind; it is never referenced by a saved project.
            let isStaging = name.hasPrefix(".import-")
            guard isStaging || UUID(uuidString: name) != nil else { continue }
            let prefix = "sources/\(name.lowercased())/"
            guard !references.contains(where: { $0.contains(prefix) }) else { continue }
            let directory = root.appendingPathComponent(name, isDirectory: true)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { continue }
            // An import into this package could in principle still be staging
            // files while it is being reopened; only cold leftovers go.
            if isStaging {
                let modified = (try? directory.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                guard modified.timeIntervalSinceNow < -3_600 else { continue }
            }
            if (try? FileManager.default.removeItem(at: directory)) != nil { collected += 1 }
        }
        return collected
    }

    static func loadProject(at packageURL: URL, readOnly: Bool = false) throws -> ProjectLoadResult {
        let session = RecordingSession(packageURL: packageURL)
        let projectURL = packageURL.appendingPathComponent("project.json")
        var primaryFailure: (any Error)?
        do {
            let data = try Data(contentsOf: projectURL)
            let sourceVersion = (
                try? JSONDecoder().decode(ProjectVersionHeader.self, from: data).version
            ) ?? 1

            // 先保护原始字节再尝试解码：若未来 schema 不兼容导致 decode 失败，
            // 备份必须已经落盘，否则旧项目将完全无法恢复。
            if !readOnly, sourceVersion < ProjectSchema.currentVersion {
                let backupURL = packageURL.appendingPathComponent(
                    "project-v\(sourceVersion)-before-migration.json"
                )
                try writeMigrationBackupIfNeeded(data, to: backupURL)
            }
            let decoded = try decodeProjectData(data)
            return ProjectLoadResult(
                project: decoded.project,
                session: session,
                recoveredFromPreviousRevision: false,
                droppedSourceSegments: decoded.droppedSourceSegments,
                upgradedSchema: sourceVersion < ProjectSchema.currentVersion
            )
        } catch let schemaError as ProjectSchemaError {
            // A project written by a newer DogSC is not corruption. Falling
            // back to an older snapshot would let the current app later
            // overwrite unknown future fields, exactly what the schema guard
            // exists to prevent.
            if case .unsupportedFutureVersion = schemaError {
                throw schemaError
            }
            primaryFailure = schemaError
        } catch {
            primaryFailure = error
        }

        let previousURL = packageURL.appendingPathComponent("project.previous.json")
        if let previousData = try? Data(contentsOf: previousURL),
           let previous = try? decodeProjectData(previousData) {
            return ProjectLoadResult(
                project: previous.project,
                session: session,
                recoveredFromPreviousRevision: true,
                droppedSourceSegments: previous.droppedSourceSegments
            )
        }
        throw primaryFailure ?? CocoaError(.fileReadCorruptFile)
    }

    private static func decodeProjectData(
        _ data: Data
    ) throws -> (project: RecorderProject, droppedSourceSegments: Int) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var project = try decoder.decode(RecorderProject.self, from: data)
        // EDT-072: Rive (.riv) and DogSC Motion JSON (.dmotion) are retired;
        // their clips and bin entries would only draw empty boxes. The file
        // on disk changes at the next save, like any edit.
        let retired: (String) -> Bool = { ["riv", "dmotion"].contains(URL(fileURLWithPath: $0).pathExtension.lowercased()) }
        project.timeline.animationClips.removeAll { retired($0.sourcePath) }
        project.timeline.mediaAssets.removeAll { retired($0.path) }
        // Validation rejects a main-track segment whose recording is missing,
        // so the repair must run before it: a dangling reference must not
        // make an otherwise healthy project unopenable.
        let repaired = RecordingSourceEditing.droppingMissingSources(from: project)
        project = repaired.project
        try ProjectValidator.validate(project)
        return (project, repaired.droppedSegments)
    }

    private static func writeMigrationBackupIfNeeded(_ data: Data, to backupURL: URL) throws {
        let fileManager = FileManager.default
        guard !fileManager.fileExists(atPath: backupURL.path) else { return }
        let temporaryURL = backupURL.deletingLastPathComponent().appendingPathComponent(
            ".migration-backup-\(UUID().uuidString).tmp"
        )
        defer { try? fileManager.removeItem(at: temporaryURL) }

        // Write complete bytes first, then atomically publish them with a
        // same-volume rename. If two opens race, the first completed backup
        // wins and the later one is intentionally discarded.
        try data.write(to: temporaryURL, options: .atomic)
        do {
            try fileManager.moveItem(at: temporaryURL, to: backupURL)
        } catch {
            guard fileManager.fileExists(atPath: backupURL.path) else { throw error }
        }
    }



    static var workingProjectsFolder: URL {
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return applicationSupport
            .appendingPathComponent("DogSC", isDirectory: true)
            .appendingPathComponent("未保存项目", isDirectory: true)
    }

    static func workingProjectURLs() -> [URL] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isDirectoryKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: workingProjectsFolder,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        )) ?? []
        return urls
            .filter { $0.pathExtension == "dogscproject" }
            .sorted {
                let left = (try? $0.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast
                let right = (try? $1.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast
                return left > right
            }
    }
}
