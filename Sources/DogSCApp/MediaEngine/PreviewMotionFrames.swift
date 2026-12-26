import CoreImage
import Foundation
import os
import RecorderCore

/// WebKit stays on its required actor. The playback engine only reads ready
/// lookahead frames; it never waits for a page snapshot or a main-thread reply.
final class PreviewMotionFrames: @unchecked Sendable {
    struct Sample {
        let prepared: PreparedMotionFrame?
        var image: CIImage? { prepared?.image }
        let pending: Bool
        let wanted: Int
        let displayed: Int?
    }

    /// A delayed producer can publish a window older than the last frame
    /// already read by Metal. Keep that frame until the producer catches up.
    /// An explicit seek can still select a frame behind the previous one.
    static func readyIndex(in indices: some Sequence<Int>, wanted: Int, floor: Int, presented: Int?) -> Int? {
        var minimum = floor
        if let presented, presented <= wanted { minimum = max(minimum, presented) }
        return indices.lazy.filter { $0 >= minimum && $0 <= wanted }.max()
    }
    private struct Content: Equatable, Sendable {
        let path: String
        let properties: [String: AnimationPropertyValue]
        let edits: [String: MotionElementEdit]
        let size: CGSize
        let budget: Int
        let prewarming: Bool
        let run: PreviewMotionRun?
    }
    private struct State: Sendable {
        var content: Content?
        var time: Double = 0
        var frames: [Int: PreparedMotionFrame] = [:]
        var lastFrame: (index: Int, image: PreparedMotionFrame)?
        var largestRasterBytes = 0
        var playbackEpoch: UInt64?
        var firstPlaybackFrame = 0
        var failures = Set<Int>()
        var sourceIsMissing = false
        var recheckAt: TimeInterval = 0
        var scheduled = false
        var lastProcessedContent: Content?
        var lastProcessedWanted: Int?
        var changed: (@Sendable () -> Void)?
        var wanted = 0
        var exact = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let enqueue: @Sendable (@escaping @Sendable () -> Void) -> Void
    @MotionPreparationActor private var buffer: HTMLMotionPreviewBuffer?
    private let cache: MotionReplayCache
    init(cache: MotionReplayCache = MotionReplayCache(),
         enqueue: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void) {
        self.cache = cache
        self.enqueue = enqueue
    }

    func image(path: String, properties: [String: AnimationPropertyValue], edits: [String: MotionElementEdit],
               time: Double, size: CGSize, memoryBudget: Int,
               didChange: @escaping @Sendable () -> Void) -> CIImage? {
        sample(path: path, properties: properties, edits: edits, time: time, size: size,
               memoryBudget: memoryBudget, exact: false, didChange: didChange).image
    }

    func sample(path: String, properties: [String: AnimationPropertyValue], edits: [String: MotionElementEdit],
                time: Double, size: CGSize, memoryBudget: Int, exact: Bool, playbackEpoch: UInt64? = nil,
                prewarming: Bool = false, run: PreviewMotionRun? = nil,
                didChange: @escaping @Sendable () -> Void) -> Sample {
        let content = Content(path: path, properties: properties, edits: edits, size: size,
                              budget: memoryBudget, prewarming: prewarming, run: run)
        let (sample, schedule) = state.withLock { s in
            if s.content != content {
                if s.content?.path != path {
                    s.sourceIsMissing = !FileManager.default.fileExists(atPath: path)
                    s.recheckAt = 0
                }
                let samePixels = s.content?.path == content.path && s.content?.properties == content.properties
                    && s.content?.edits == content.edits
                if !samePixels || s.content?.size != size {
                    s.largestRasterBytes = 0
                    s.frames.removeAll()
                }
                if !samePixels {
                    s.lastFrame = nil
                    s.playbackEpoch = nil
                }
                s.failures.removeAll()
            }
            s.content = content
            s.time = time; s.wanted = Int((max(time, 0) * HTMLMotionPreviewBuffer.frameRate + 1e-6).rounded(.down))
            s.changed = didChange
            s.exact = exact
            if s.playbackEpoch != playbackEpoch {
                s.playbackEpoch = playbackEpoch
                // Keep the anchor fixed as audio advances. A late first
                // paint can catch up, but a frame from before a seek cannot.
                s.firstPlaybackFrame = max(s.wanted - 1, 0)
            }
            let floor = playbackEpoch == nil ? 0 : s.firstPlaybackFrame
            if let index = Self.readyIndex(in: s.frames.keys, wanted: s.wanted, floor: floor,
                                           presented: playbackEpoch == nil ? nil : s.lastFrame?.index),
               let image = s.frames[index] {
                s.lastFrame = (index, image)
            }
            let failed = s.sourceIsMissing || s.failures.contains(s.wanted)
            let fallback = s.lastFrame.flatMap { frame in
                frame.index >= floor && (playbackEpoch == nil || frame.index <= s.wanted + 1) ? frame.image : nil
            }
            let original = s.frames[s.wanted].flatMap { $0.playbackOnly ? nil : $0 }
            let pixels = exact && !failed ? original : fallback
            // A file can come back at the same path (e.g. an atomic save).
            // Recheck on the next sampled frame, never poll an idle project.
            let now = ProcessInfo.processInfo.systemUptime
            let needsPreparation = now >= s.recheckAt || !failed && (
                s.lastProcessedContent != content
                || s.lastProcessedWanted != s.wanted
            )
            let schedule = needsPreparation && !s.scheduled
            if schedule {
                s.recheckAt = now + 0.55
                s.scheduled = true
            }
            let displayed = pixels == nil ? nil : (exact && !failed ? s.wanted : s.lastFrame?.index)
            return (Sample(prepared: pixels, pending: pixels == nil && !failed,
                           wanted: s.wanted, displayed: displayed), schedule)
        }
        if schedule { Task(priority: .userInitiated) { @MotionPreparationActor [self] in process() } }
        return sample
    }

    func measuredBytes(for size: CGSize) -> Int? {
        state.withLock { s in
            guard s.content?.size == size, s.largestRasterBytes > 0 else { return nil }
            return s.largestRasterBytes
        }
    }

    /// Keep a recent fallback for a sudden reveal without continuously
    /// snapshotting a page underneath an opaque, full-canvas bitmap.
    func needsCoveredRefresh(at time: Double, epoch: UInt64) -> Bool {
        state.withLock { $0.playbackEpoch != epoch || abs($0.time - time) >= 0.1 }
    }

    func reset(keepingPages: Bool = false) {
        state.withLock { s in
            s.content = nil; s.frames.removeAll(); s.lastFrame = nil; s.failures.removeAll(); s.changed = nil
            s.lastProcessedContent = nil; s.lastProcessedWanted = nil
            s.playbackEpoch = nil; s.firstPlaybackFrame = 0
        }
        Task(priority: .userInitiated) { @MotionPreparationActor [self] in
            guard state.withLock({ $0.content == nil }) else { return }
            buffer?.reset(keepingPages: keepingPages)
            if !keepingPages { buffer = nil }
        }
    }
    @MotionPreparationActor private func process() {
        let request = state.withLock { s in
            s.scheduled = false
            s.lastProcessedContent = s.content
            s.lastProcessedWanted = s.wanted
            return (s.content, s.time)
        }
        guard let content = request.0 else { return }
        if buffer == nil { buffer = .forPreview(path: content.path, cache: cache) }
        guard let buffer else { return }
        buffer.onFramesChanged = { [weak self, weak buffer] in
            guard let self, let buffer else { return }
            self.publish(buffer, content: content)
        }
        _ = buffer.image(path: content.path, properties: content.properties, edits: content.edits,
            time: request.1, size: content.size, memoryBudget: content.budget, prewarming: content.prewarming,
            run: content.run, didChange: {})
        publish(buffer, content: content)
    }
    @MotionPreparationActor private func publish(_ buffer: HTMLMotionPreviewBuffer, content: Content) {
        let frames = buffer.preparedFrames, failures = buffer.failedFrameIndices, missing = buffer.sourceIsMissing
        let changed = state.withLock { s -> (@Sendable () -> Void)? in
            guard s.content == content else { return nil }
            // Cache fills must not request another stationary drawable.
            let wanted = s.wanted
            let floor = s.playbackEpoch == nil ? 0 : s.firstPlaybackFrame
            let presented = s.playbackEpoch == nil ? nil : s.lastFrame?.index
            let exact = s.exact
            func visible(_ values: [Int: PreparedMotionFrame]) -> CIImage? {
                if exact { return values[wanted].flatMap { $0.playbackOnly ? nil : $0.image } }
                return Self.readyIndex(in: values.keys, wanted: wanted, floor: floor,
                                       presented: presented).flatMap { values[$0]?.image }
            }
            let changed = !content.prewarming && (
                visible(s.frames) !== visible(frames)
                || s.failures.contains(wanted) != failures.contains(wanted)
                || s.sourceIsMissing != missing
            )
            if missing || (frames.isEmpty && !s.frames.isEmpty) {
                s.lastFrame = nil
            }
            for image in frames.values {
                s.largestRasterBytes = max(s.largestRasterBytes, image.rasterBytes)
            }
            s.frames = frames; s.failures = failures; s.sourceIsMissing = missing
            return changed ? s.changed : nil
        }
        if let changed { enqueue(changed) }
    }
}

extension SharedPreviewEngine {
    func makeMotionBuffer() -> PreviewMotionFrames {
        PreviewMotionFrames(cache: motionReplay) { [weak self] action in self?.renderQueue.async(execute: action) }
    }
}
