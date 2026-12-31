import AVFoundation
import Darwin
import Foundation
import RecorderCore

/// Process-owned scratch files. Normal exit removes them; the next process
/// also reclaims workspaces left by a crash without touching a running app.
private enum AudioSourceProcessDirectory {
    static func make() -> URL {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("dogsc-audio-sources", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let legacy = FileManager.default.temporaryDirectory.appendingPathComponent("dogsc-program-audio", isDirectory: true)
        for workspace in [base, legacy] {
            for url in (try? FileManager.default.contentsOfDirectory(at: workspace, includingPropertiesForKeys: nil)) ?? [] {
                if let pid = url.lastPathComponent.split(separator: "-").first.flatMap({ Int32($0) }),
                   kill(pid, 0) != 0, errno == ESRCH { try? FileManager.default.removeItem(at: url) }
            }
        }
        let directory = base.appendingPathComponent("\(ProcessInfo.processInfo.processIdentifier)-\(UUID())", isDirectory: true)
        atexit { try? FileManager.default.removeItem(at: AudioWorkspace.root) }
        return directory
    }
}

enum AudioWorkspace {
    static let root = AudioSourceProcessDirectory.make()
}

/// A source identity never includes cuts, faders, timeline placement or duration.
struct AudioSourceKey: Codable, Hashable, Sendable {
    let file: EditorMediaFileVersion
    let trackID: CMPersistentTrackID
    let boostsLoudness: Bool
    /// Omitted for existing voice and pass-through entries. System recordings
    /// use a distinct disk key even when also used as a plain imported clip.
    var calibration: AudioLoudnessAnalyzer.Calibration?

    func validate() throws {
        guard file == EditorMediaFileVersion(url: URL(fileURLWithPath: file.standardizedPath)) else {
            throw VideoExporterError.exportFailed("声音素材已变化，请重新打开项目后重试。")
        }
    }
}

/// Caches source PCM shared by every edit and export. Cancellation
/// retires a job only when its last consumer leaves; an export can safely join
/// source preparation. Eviction releases only the cache lease, never a playing file.
actor AudioSourceCache {
    static let shared = AudioSourceCache(persistentDirectory: AudioSourceDiskCache.applicationDirectory)
    private struct Job {
        let id: UUID
        let task: Task<Void, Never>
        var consumers: Set<UUID>
        var waiters: [UUID: CheckedContinuation<PreparedAudioSource?, any Error>] = [:]
    }
    private struct Entry {
        let key: AudioSourceKey
        let audio: PreparedAudioSource?
        let bytes: Int64
    }
    private var jobs: [(key: AudioSourceKey, job: Job)] = []
    private var entries: [Entry] = []
    private let capacity: Int
    private let byteLimit: Int64
    private let renderer: @Sendable (AudioSourceKey) async throws -> PreparedAudioSource?
    private let diskCache: AudioSourceDiskCache?
    private(set) var renderCount = 0

    init(capacity: Int = 32, byteLimit: Int64 = 1_024 * 1_024 * 1_024,
         persistentDirectory: URL? = nil,
         renderer: @escaping @Sendable (AudioSourceKey) async throws -> PreparedAudioSource? = PreparedAudioSource.render) {
        self.capacity = max(capacity, 0)
        self.byteLimit = max(byteLimit, 0)
        self.renderer = renderer
        diskCache = persistentDirectory.map { AudioSourceDiskCache(root: $0) }
    }

    var pendingConsumerCount: Int { jobs.reduce(0) { $0 + $1.job.consumers.count } }

    func source(for request: AudioSourceKey) async throws -> PreparedAudioSource? {
        try Task.checkCancellation()
        try request.validate()
        if let index = entries.firstIndex(where: { $0.key == request }) {
            let entry = entries.remove(at: index)
            if entry.audio.map({ FileManager.default.fileExists(atPath: $0.url.path) }) ?? true {
                entries.append(entry)
                return entry.audio
            }
        }
        let consumer = UUID()
        let jobID: UUID
        if let index = jobs.firstIndex(where: { $0.key == request }) {
            jobs[index].job.consumers.insert(consumer)
            jobID = jobs[index].job.id
        } else {
            let id = UUID()
            jobID = id
            let renderer = self.renderer
            let diskCache = self.diskCache
            let task = Task.detached(priority: .userInitiated) {
                let outcome: Result<PreparedAudioSource?, any Error>
                do {
                    let audio: PreparedAudioSource?
                    if let restored = diskCache?.restore(request) {
                        audio = restored
                    } else {
                        await self.noteRender()
                        if let rendered = try await renderer(request) {
                            audio = (try? diskCache?.store(rendered, key: request)) ?? rendered
                            if let diskCache { Task.detached(priority: .utility) { diskCache.prune() } }
                        } else {
                            audio = nil
                        }
                    }
                    outcome = .success(audio)
                } catch {
                    outcome = .failure(error)
                }
                await self.complete(job: id, request: request, outcome: outcome)
            }
            jobs.append((request, Job(id: id, task: task, consumers: [consumer])))
        }
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<PreparedAudioSource?, any Error>) in
                self.attach(continuation: continuation, toJob: jobID, consumer: consumer)
            }
        } onCancel: {
            Task { await self.release(job: jobID, consumer: consumer) }
        }
        try Task.checkCancellation()
        try request.validate()
        return result
    }

    private func noteRender() { renderCount += 1 }

    private func attach(
        continuation: CheckedContinuation<PreparedAudioSource?, any Error>,
        toJob id: UUID,
        consumer: UUID
    ) {
        guard !Task.isCancelled,
              let index = jobs.firstIndex(where: { $0.job.id == id }),
              jobs[index].job.consumers.contains(consumer) else {
            release(job: id, consumer: consumer)
            continuation.resume(throwing: CancellationError())
            return
        }
        jobs[index].job.waiters[consumer] = continuation
    }

    private func complete(
        job id: UUID,
        request: AudioSourceKey,
        outcome: Result<PreparedAudioSource?, any Error>
    ) {
        guard let index = jobs.firstIndex(where: { $0.job.id == id }) else { return }
        let finished = jobs.remove(at: index).job
        let finalOutcome: Result<PreparedAudioSource?, any Error>
        switch outcome {
        case let .success(result):
            do {
                try request.validate()
                cache(result: result, for: request)
                finalOutcome = .success(result)
            } catch {
                finalOutcome = .failure(error)
            }
        case let .failure(error):
            finalOutcome = .failure(error)
        }
        for continuation in finished.waiters.values {
            continuation.resume(with: finalOutcome)
        }
    }

    private func cache(result: PreparedAudioSource?, for request: AudioSourceKey) {
        let bytes = result.flatMap {
            (try? FileManager.default.attributesOfItem(atPath: $0.url.path)[.size] as? NSNumber)?.int64Value
        } ?? 0
        entries.append(Entry(key: request, audio: result, bytes: bytes))
        // Keep one oversized source reusable instead of duplicating
        // a file still leased by an active editor or export.
        while entries.count > capacity || (entries.count > 1 && entries.reduce(Int64(0), { $0 + $1.bytes }) > byteLimit) {
            entries.removeFirst()
        }
    }

    private func release(job id: UUID, consumer: UUID) {
        guard let index = jobs.firstIndex(where: { $0.job.id == id }) else { return }
        jobs[index].job.consumers.remove(consumer)
        let waiter = jobs[index].job.waiters.removeValue(forKey: consumer)
        if jobs[index].job.consumers.isEmpty {
            jobs.remove(at: index).job.task.cancel()
        }
        waiter?.resume(throwing: CancellationError())
    }

    func removeAll() {
        entries.removeAll()
    }
}
