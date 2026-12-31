import AppKit
import Foundation
import os
import RecorderCore

struct RecoveryManifestInfo: Equatable, Sendable {
    let state: String
    let fileSize: Int64
}

private struct RecoveryManifest: Codable, Sendable {
    var state: String
    var canRecover: Bool { Self.recoverableStates.contains(state) }
    static let recoverableStates: Set<String> = ["recording", "paused", "failed"]
    var updatedAt: String
    var screenFile: String
    var targetFrameRate: Int
    var containerMode: String
    var fragmentIntervalSeconds: Int
    var screenFileSize: Int64?
    var receivedFrames: Int?
    var deliveredFrames: Int?
    var estimatedDroppedFrames: Int?
    var actualFramesPerSecond: Double?
    var maxFrameInterval: Double?
    var frameIntervalP50: Double?
    var frameIntervalP95: Double?
    var frameIntervalP99: Double?
    var frameIntervalsOver25Milliseconds: Int?
    var frameIntervalsOver33Milliseconds: Int?
    var frameIntervalsOver50Milliseconds: Int?
    var maximumConsecutiveFrameIntervalsOver33Milliseconds: Int?
    var cameraDiagnostics: CameraCaptureDiagnostics?
    var systemAudioDiagnostics: AudioCaptureDiagnostics?
    var microphoneDiagnostics: AudioCaptureDiagnostics?
    var performanceDiagnosticsFile: String?
    var performanceSummary: RecordingPerformanceSummary?
}

struct ProjectVersionHeader: Decodable {
    var version: Int?
}

struct RecentProjectSummary: Identifiable, Equatable, Sendable {
    let url: URL
    let title: String
    let hasAuthoredTitle: Bool
    let isEdited: Bool

    var id: String { url.path }

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if hasAuthoredTitle, !trimmed.isEmpty {
            return trimmed
        }
        let base = url.deletingPathExtension().lastPathComponent
        if base.hasPrefix("录屏-") || base.hasPrefix("录制-") {
            let stripped = base.replacingOccurrences(of: "录屏-", with: "").replacingOccurrences(of: "录制-", with: "")
            let components = stripped.split(separator: "-")
            if components.count >= 5 {
                return "录屏 \(components[1])-\(components[2]) \(components[3]):\(components[4])"
            }
        }
        return trimmed.isEmpty ? base : trimmed
    }

    var menuTitle: String {
        let statusTag = appLocalized(isEdited ? "已编辑" : "未编辑")
        let iconPrefix = isEdited ? "🎬" : "📄"
        return "\(iconPrefix) \(displayTitle) (\(statusTag))"
    }
}

/// One source of truth for automatic recording names. The human-facing title
/// and package filename intentionally share this value so Finder, the editor
/// and the Dock never describe the same take differently.
enum RecordingProjectNaming {
    /// The review field edits a visible project name, not a path. In
    /// particular, pasted Finder names must not create hidden packages.
    static func reviewTitle(_ draft: String?, original: String) -> String {
        guard var name = draft?.trimmingCharacters(in: .whitespacesAndNewlines),
              name != original else { return original }
        let suffix = ".dogscproject"
        if name.lowercased().hasSuffix(suffix) { name.removeLast(suffix.count) }
        let separators = CharacterSet.newlines.union(CharacterSet(charactersIn: "\0\t"))
        name = name.components(separatedBy: separators).joined(separator: " ")
        name = String(name.drop(while: { $0 == "." || $0.isWhitespace }))
        return ProjectStore.sanitizedPackageBaseName(name) ?? original
    }

    static func title(
        for configuration: CaptureConfiguration,
        createdAt: Date
    ) -> String {
        "\(sourceName(for: configuration)) · \(timestamp(createdAt))"
    }

    static func isAutomaticTitle(
        _ title: String,
        configuration: CaptureConfiguration,
        createdAt: Date
    ) -> Bool {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
            == self.title(for: configuration, createdAt: createdAt)
    }

    private static func sourceName(
        for configuration: CaptureConfiguration
    ) -> String {
        switch configuration.source {
        case .display:
            return "屏幕"
        case .window:
            return firstNonempty(
                configuration.selectedApplicationName,
                configuration.windowName
            ) ?? "窗口"
        case .area:
            return "区域"
        case .cameraOnly:
            return firstNonempty(configuration.cameraDeviceName) ?? "摄像头"
        case .device:
            return firstNonempty(configuration.deviceName) ?? "iOS 设备"
        }
    }

    private static func firstNonempty(_ values: String?...) -> String? {
        values.lazy
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    private static let timestampFormatterLock = OSAllocatedUnfairLock<DateFormatter>(initialState: {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return formatter
    }())

    private static func timestamp(_ date: Date) -> String {
        timestampFormatterLock.withLock { $0.string(from: date) }
    }
}


private let recentProjectsDefaultsKey = "cn.laogou.dogsc.recent-project-paths"
@MainActor private var systemRecentProjectsSynchronizationToken: UInt64 = 0

extension ProjectStore {
    static func writeRecoveryManifest(
        state: String,
        session: RecordingSession,
        frameRate: OutputFrameRate,
        measurement: FrameRateMeasurement? = nil,
        cameraDiagnostics: CameraCaptureDiagnostics? = nil,
        systemAudioDiagnostics: AudioCaptureDiagnostics? = nil,
        microphoneDiagnostics: AudioCaptureDiagnostics? = nil,
        performanceSummary: RecordingPerformanceSummary? = nil,
        screenRelativePath: String = "media/screen-0001.mp4"
    ) throws {
        var screenFileSize: Int64?
        if let attributes = try? FileManager.default.attributesOfItem(
            atPath: session.packageURL.appendingPathComponent(screenRelativePath).path
        ), let size = attributes[.size] as? NSNumber {
            screenFileSize = size.int64Value
        }
        let manifest = RecoveryManifest(
            state: state,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            screenFile: screenRelativePath,
            targetFrameRate: frameRate.rawValue,
            containerMode: "fragmented-mp4",
            fragmentIntervalSeconds: RecordingSession.movieFragmentIntervalSeconds,
            screenFileSize: screenFileSize,
            receivedFrames: measurement?.receivedFrames,
            deliveredFrames: measurement?.deliveredFrames,
            estimatedDroppedFrames: measurement?.estimatedDroppedFrames,
            actualFramesPerSecond: measurement?.actualFramesPerSecond,
            maxFrameInterval: measurement?.maxFrameInterval,
            frameIntervalP50: measurement?.intervalDiagnostics.p50,
            frameIntervalP95: measurement?.intervalDiagnostics.p95,
            frameIntervalP99: measurement?.intervalDiagnostics.p99,
            frameIntervalsOver25Milliseconds: measurement?
                .intervalDiagnostics.over25Milliseconds,
            frameIntervalsOver33Milliseconds: measurement?
                .intervalDiagnostics.over33Milliseconds,
            frameIntervalsOver50Milliseconds: measurement?
                .intervalDiagnostics.over50Milliseconds,
            maximumConsecutiveFrameIntervalsOver33Milliseconds: measurement?
                .intervalDiagnostics.maximumConsecutiveOver33Milliseconds,
            cameraDiagnostics: cameraDiagnostics,
            systemAudioDiagnostics: systemAudioDiagnostics,
            microphoneDiagnostics: microphoneDiagnostics,
            performanceDiagnosticsFile: performanceSummary == nil
                ? nil : "recovery/recording-performance.jsonl",
            performanceSummary: performanceSummary
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(manifest)
        try data.write(to: session.recoveryManifestURL, options: .atomic)
    }

    /// Updates only the final-file frame-rate measurement fields inside an
    /// existing completed `recovery.json` manifest, preserving
    /// `performanceSummary`, `performanceDiagnosticsFile`, and all other
    /// diagnostic fields untouched.
    static func updateRecoveryManifestMeasurement(
        _ measurement: FrameRateMeasurement,
        session: RecordingSession
    ) throws {
        let data = try Data(contentsOf: session.recoveryManifestURL)
        var manifest = try JSONDecoder().decode(RecoveryManifest.self, from: data)
        guard manifest.state == "complete" else { return }
        manifest.updatedAt = ISO8601DateFormatter().string(from: Date())
        manifest.receivedFrames = measurement.receivedFrames
        manifest.deliveredFrames = measurement.deliveredFrames
        manifest.estimatedDroppedFrames = measurement.estimatedDroppedFrames
        manifest.actualFramesPerSecond = measurement.actualFramesPerSecond
        manifest.maxFrameInterval = measurement.maxFrameInterval
        manifest.frameIntervalP50 = measurement.intervalDiagnostics.p50
        manifest.frameIntervalP95 = measurement.intervalDiagnostics.p95
        manifest.frameIntervalP99 = measurement.intervalDiagnostics.p99
        manifest.frameIntervalsOver25Milliseconds = measurement.intervalDiagnostics.over25Milliseconds
        manifest.frameIntervalsOver33Milliseconds = measurement.intervalDiagnostics.over33Milliseconds
        manifest.frameIntervalsOver50Milliseconds = measurement.intervalDiagnostics.over50Milliseconds
        manifest.maximumConsecutiveFrameIntervalsOver33Milliseconds = measurement.intervalDiagnostics.maximumConsecutiveOver33Milliseconds
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let updated = try encoder.encode(manifest)
        try updated.write(to: session.recoveryManifestURL, options: .atomic)
    }

    /// Keep the original measurements and diagnostics. A new file at the
    /// same path must pass its own decode check before leaving recovery.
    static func markRecovered(session: RecordingSession, verified: EditorMediaFileVersion) throws {
        let data = try Data(contentsOf: session.recoveryManifestURL)
        var manifest = try JSONDecoder().decode(RecoveryManifest.self, from: data)
        guard manifest.canRecover,
              let url = resolve(relativePath: manifest.screenFile, session: session),
              verified == EditorMediaFileVersion(url: url) else {
            throw RecordingRecoveryError.unreadableRecording
        }
        manifest.state = "recovered"
        manifest.updatedAt = ISO8601DateFormatter().string(from: Date())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(manifest).write(to: session.recoveryManifestURL, options: .atomic)
    }

    static func recoveryManifest(at packageURL: URL) -> RecoveryManifestInfo? {
        let session = RecordingSession(packageURL: packageURL)
        guard let data = try? Data(contentsOf: session.recoveryManifestURL),
              let manifest = try? JSONDecoder().decode(RecoveryManifest.self, from: data),
              !manifest.state.isEmpty,
              let screenURL = resolve(relativePath: manifest.screenFile, session: session)
        else { return nil }
        let attributes = try? FileManager.default.attributesOfItem(atPath: screenURL.path)
        let fileSize = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        return RecoveryManifestInfo(
            state: manifest.state,
            fileSize: fileSize
        )
    }

    /// Appends one low-frequency sample without rewriting the growing history.
    /// This runs from the two-second recovery heartbeat, never a media callback.
    static func appendRecordingPerformanceSample(
        _ sample: RecordingPerformanceSample,
        session: RecordingSession
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var line = try encoder.encode(sample)
        line.append(0x0A)
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: session.recordingDiagnosticsURL.path) {
            try line.write(to: session.recordingDiagnosticsURL, options: .atomic)
            return
        }
        let handle = try FileHandle(forWritingTo: session.recordingDiagnosticsURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
    }

    static func isRecoverableProject(at packageURL: URL) -> Bool {
        guard let manifest = recoveryManifest(at: packageURL) else { return false }
        return RecoveryManifest.recoverableStates.contains(manifest.state) && manifest.fileSize > 1_024
    }

    static func recoverableProjectURLs(
        limit: Int = 8,
        recentCandidates: [URL]? = nil
    ) -> [URL] {
        (workingProjectURLs() + (recentCandidates ?? recentProjectURLs(limit: 50)))
            .filter(isRecoverableProject(at:))
            .prefix(max(limit, 0))
            .map { $0 }
    }

    @MainActor
    static func registerRecentProject(_ packageURL: URL) {
        ProjectLibraryIndex.shared.register(packageURL)
        let path = packageURL.standardizedFileURL.path
        var paths = defaults.stringArray(forKey: recentProjectsDefaultsKey) ?? []
        paths.removeAll { rememberedPath in
            let rememberedURL = URL(
                fileURLWithPath: rememberedPath,
                isDirectory: true
            ).standardizedFileURL
            return !FileManager.default.fileExists(
                atPath: rememberedURL.appendingPathComponent("project.json").path
            )
        }
        paths.removeAll { URL(fileURLWithPath: $0).standardizedFileURL.path == path }
        paths.insert(path, at: 0)
        defaults.set(Array(paths.prefix(20)), forKey: recentProjectsDefaultsKey)

        // Opening/creating a project is the authoritative recency event. The
        // Rebuild once after the current transition; the menu itself remains
        // read-only and never guesses recency from package modification dates.
        scheduleSystemRecentProjectsSynchronization()
    }

    @MainActor
    static func forgetRecentProject(_ packageURL: URL) {
        ProjectLibraryIndex.shared.forget(packageURL)
        let forgottenPath = packageURL.standardizedFileURL.path
        var paths = defaults.stringArray(forKey: recentProjectsDefaultsKey) ?? []
        paths.removeAll {
            URL(fileURLWithPath: $0).standardizedFileURL.path == forgottenPath
        }
        defaults.set(Array(paths.prefix(20)), forKey: recentProjectsDefaultsKey)
        scheduleSystemRecentProjectsSynchronization()
    }

    /// LaunchServices owns the Dock's recent-file section and may perform slow
    /// bookmark work while rebuilding it. Never put that work between a
    /// completed recording and `phase = .editor`; the app-owned recent list is
    /// already updated synchronously, while the system list can safely follow
    /// after the editor has been presented.
    @MainActor
    private static func scheduleSystemRecentProjectsSynchronization() {
        guard AppIdentity.isApplication else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            synchronizeSystemRecentProjects()
        }
    }

    /// The Dock's file-icon section is owned by macOS, independently from the
    /// app's own project catalog. Rebuild that list from valid project packages
    /// so deleted paths, old test packages and rename aliases cannot survive as
    /// stale or duplicate Dock entries. `noteNewRecentDocumentURL` promotes each
    /// URL to the front, so publish oldest first and the newest one last.
    @MainActor
    @discardableResult
    static func synchronizeSystemRecentProjects(limit: Int = 20) -> Bool {
        systemRecentProjectsSynchronizationToken &+= 1
        let requestedSynchronization = systemRecentProjectsSynchronizationToken
        let maxCount = NSDocumentController.shared.maximumRecentDocumentCount
        Task.detached(priority: .utility) {
            let validProjects = recentProjectURLs(limit: limit)
            let publishedProjects = Array(validProjects.prefix(maxCount))
            await MainActor.run {
                guard systemRecentProjectsSynchronizationToken == requestedSynchronization else {
                    return
                }
                let controller = NSDocumentController.shared
                // `clearRecentDocuments` persists through LaunchServices rather than
                // completing synchronously. Publishing the newest project in the same
                // run-loop turn races that clear; split clearing and publication into
                // two phases guarded by the synchronization token.
                controller.clearRecentDocuments(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    guard systemRecentProjectsSynchronizationToken == requestedSynchronization else {
                        return
                    }
                    for projectURL in publishedProjects.reversed() {
                        controller.noteNewRecentDocumentURL(projectURL)
                    }
                }
            }
        }
        return true
    }

    static func recentProjectURLs(limit: Int = 8) -> [URL] {
        let remembered = (defaults.stringArray(forKey: recentProjectsDefaultsKey) ?? [])
            .map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
            .filter {
                FileManager.default.fileExists(
                    atPath: $0.appendingPathComponent("project.json").path
                )
            }
        let projectsFolder = savedProjectsFolder
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isDirectoryKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: projectsFolder,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        )) ?? []

        let discovered = urls
            .filter { $0.pathExtension == "dogscproject" }
            .sorted {
                let left = (try? $0.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast
                let right = (try? $1.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast
                return left > right
            }
        var seen = Set<String>()
        return (remembered + discovered)
            .filter { seen.insert($0.standardizedFileURL.path).inserted }
            .prefix(max(limit, 0))
            .map { $0 }
    }

    private struct EmptySummaryClip: Decodable {}

    private struct ProjectSummaryTimelineHeader: Decodable {
        var sourceSequence: SourceSequence?
        var zoomClips: [EmptySummaryClip]?
        var screenMotionClips: [EmptySummaryClip]?
        var cameraMotionClips: [EmptySummaryClip]?
    }

    private struct ProjectSummaryHeader: Decodable {
        var version: Int?
        var title: String?
        var createdAt: Date?
        var capture: CaptureConfiguration?
        var timeline: ProjectSummaryTimelineHeader?
    }

    static func projectSummary(at packageURL: URL) -> RecentProjectSummary {
        let projectURL = packageURL.appendingPathComponent("project.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: projectURL),
              let header = try? decoder.decode(ProjectSummaryHeader.self, from: data),
              let version = header.version,
              (ProjectSchema.minimumSupportedVersion...ProjectSchema.currentVersion).contains(version),
              let timeline = header.timeline else {
            let base = packageURL.deletingPathExtension().lastPathComponent
            return RecentProjectSummary(
                url: packageURL,
                title: base,
                hasAuthoredTitle: false,
                isEdited: false
            )
        }
        let rawTitle = (header.title ?? "未命名录制").trimmingCharacters(in: .whitespacesAndNewlines)
        let hasAutomaticSourceTitle = RecordingProjectNaming.isAutomaticTitle(
            rawTitle,
            configuration: header.capture ?? CaptureConfiguration(),
            createdAt: header.createdAt ?? Date()
        )
        let hasAuthoredTitle = !rawTitle.isEmpty
            && rawTitle != "未命名录制"
            && !rawTitle.hasPrefix("录屏-")
            && !rawTitle.hasPrefix("录制-")
            && !hasAutomaticSourceTitle
        let isEdited = hasAuthoredTitle
            || (timeline.sourceSequence ?? .fullRecording) != .fullRecording
            || !(timeline.zoomClips ?? []).isEmpty
            || !(timeline.screenMotionClips ?? []).isEmpty
            || !(timeline.cameraMotionClips ?? []).isEmpty
        return RecentProjectSummary(
            url: packageURL,
            title: rawTitle.isEmpty ? packageURL.deletingPathExtension().lastPathComponent : rawTitle,
            hasAuthoredTitle: hasAuthoredTitle,
            isEdited: isEdited
        )
    }

    static func recentProjectSummaries(limit: Int = 8) -> [RecentProjectSummary] {
        recentProjectURLs(limit: limit).map { projectSummary(at: $0) }
    }

    static func renamePackageDestination(at currentURL: URL, toTitle newTitle: String) -> URL {
        guard let sanitized = sanitizedPackageBaseName(newTitle) else { return currentURL }

        let parent = currentURL.deletingLastPathComponent()
        var destination = parent.appendingPathComponent("\(sanitized).dogscproject", isDirectory: true)
        guard destination.standardizedFileURL.path != currentURL.standardizedFileURL.path else {
            return currentURL
        }

        var suffix = 2
        while FileManager.default.fileExists(atPath: destination.path),
              destination.standardizedFileURL.path != currentURL.standardizedFileURL.path {
            destination = parent.appendingPathComponent("\(sanitized)-\(suffix).dogscproject", isDirectory: true)
            suffix += 1
        }
        return destination
    }

    @MainActor
    static func recordMovedRecentProject(from oldURL: URL, to newURL: URL) {
        ProjectLibraryIndex.shared.moved(from: oldURL, to: newURL)
        let oldPath = oldURL.standardizedFileURL.path
        let newPath = newURL.standardizedFileURL.path
        var paths = defaults.stringArray(forKey: recentProjectsDefaultsKey) ?? []
        paths.removeAll { $0 == oldPath }
        paths.removeAll { $0 == newPath }
        paths.insert(newPath, at: 0)
        defaults.set(Array(paths.prefix(20)), forKey: recentProjectsDefaultsKey)
        scheduleSystemRecentProjectsSynchronization()
    }

    static func sanitizedPackageBaseName(_ title: String?) -> String? {
        guard let title else { return nil }
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let sanitized = title
            .components(separatedBy: invalid)
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return sanitized.isEmpty ? nil : sanitized
    }
}
