import CoreImage
import Foundation
import os
import QuartzCore

/// Explicit, bounded diagnostics. Release does nothing unless launched with
/// DOGSC_PREVIEW_DIAGNOSTICS=1; no per-second production logs or frame images.
/// All shared state is lock-protected, and CI waits run on a utility collector,
/// never the main actor or the serial composition/presentation queue.
final class PreviewFrameDiagnostics: @unchecked Sendable {
    struct Frame: Sendable {
        let owner: PreviewFrameDiagnostics
        let captureID: UInt64
        let index: Int
        var queuedAt: CFTimeInterval
        let collectsRenderInfo: Bool

        func enqueued() -> Frame {
            var copy = self
            copy.queuedAt = CACurrentMediaTime()
            return copy
        }
    }

    private struct Motion {
        let target: MotionElementTarget
        let requested: Int
        let sampled: Int?
        let width: Int
        let raster: Int?
        let preparationMS: Double?
        let replay: Bool
        let opaque: Bool
    }

    private struct Measurement {
        var motions: [Motion] = []
        var screenRevision: UInt64?
        var clockErrorMS: Double?
        let outputTime: TimeInterval
        let target: CFTimeInterval
        let evaluationMS: Double
        var queueMS: Double?
        var graphMS: Double?
        var drawableWaitMS: Double?
        var encodeMS: Double?
        var presentedAt: CFTimeInterval?
        var skipped = false
        var compileMS: Double?
        var executionMS: Double?
        var passes: Int?
        var pixels: Int?
        var submitted = false
        var failed = false
    }

    private struct Capture {
        let epoch: UInt64
        let startedAt: CFTimeInterval
        var measurements: [Measurement] = []
        var lastInfoSampleAt: CFTimeInterval = 0
    }

    private let lock = NSLock()
    private var captures: [UInt64: Capture] = [:]
    private var lastEpoch: UInt64?
    private var captureCount: UInt64 = 0
    private var pendingRenderInfo = 0
    private let collector = DispatchQueue(label: "cn.laogou.dogsc.preview-diagnostics", qos: .utility)
    private static let logger = Logger(subsystem: "cn.laogou.dogsc", category: "preview-diagnostics")

    static func configured() -> PreviewFrameDiagnostics? {
        ProcessInfo.processInfo.environment["DOGSC_PREVIEW_DIAGNOSTICS"] == "1"
            ? PreviewFrameDiagnostics() : nil
    }

    func beginFrame(epoch: UInt64, outputTime: TimeInterval, target: CFTimeInterval,
                    evaluationMS: Double) -> Frame? {
        let now = CACurrentMediaTime()
        return lock.withLock {
            if lastEpoch != epoch {
                guard captureCount < 3 else { return nil }
                captureCount += 1
                lastEpoch = epoch
                captures[captureCount] = Capture(epoch: epoch, startedAt: now)
                let id = captureCount
                collector.asyncAfter(deadline: .now() + 11) { [weak self] in self?.report(id) }
            }
            let id = captureCount
            guard let startedAt = captures[id]?.startedAt, now - startedAt < 10,
                  let count = captures[id]?.measurements.count, count < 900 else { return nil }
            // Mutate in place; copying Capture here would copy its entire
            // measurement array on every append and distort the CPU timings.
            let collectInfo = now - (captures[id]?.lastInfoSampleAt ?? now) >= 0.25
                && pendingRenderInfo < 4
            if collectInfo { captures[id]?.lastInfoSampleAt = now }
            let frame = Frame(owner: self, captureID: id, index: count,
                              queuedAt: now, collectsRenderInfo: collectInfo)
            captures[id]?.measurements.append(Measurement(outputTime: outputTime, target: target,
                                                         evaluationMS: evaluationMS))
            return frame
        }
    }

    private func update(_ frame: Frame, _ change: (inout Measurement) -> Void) {
        lock.withLock {
            guard captures[frame.captureID]?.measurements.indices.contains(frame.index) == true else { return }
            change(&captures[frame.captureID]!.measurements[frame.index])
        }
    }

    func motion(_ frame: Frame, target: MotionElementTarget, sample: PreviewMotionFrames.Sample, width: Int) {
        update(frame) {
            $0.motions.append(Motion(target: target, requested: sample.wanted, sampled: sample.displayed, width: width,
                                     raster: sample.prepared?.rasterWidth, preparationMS: sample.prepared?.preparationMS,
                                     replay: sample.prepared?.replay ?? false, opaque: sample.prepared?.opaque ?? false))
        }
    }

    func screen(_ frame: Frame, revision: UInt64) {
        update(frame) { $0.screenRevision = revision }
    }

    func encoded(_ frame: Frame, queueMS: Double, graphMS: Double,
                 drawableWaitMS: Double, encodeMS: Double) {
        update(frame) {
            $0.queueMS = queueMS; $0.graphMS = graphMS
            $0.drawableWaitMS = drawableWaitMS; $0.encodeMS = encodeMS; $0.submitted = true
        }
    }

    func failed(_ frame: Frame) { update(frame) { $0.failed = true } }

    func presented(_ frame: Frame, at time: CFTimeInterval, mediaTime: Double? = nil) {
        update(frame) {
            if time > 0, let mediaTime, mediaTime.isFinite { $0.clockErrorMS = abs($0.outputTime - mediaTime) * 1_000 }
            if time > 0 { $0.presentedAt = time } else { $0.skipped = true }
        }
    }

    func collectRenderInfo(_ task: CIRenderTask, for frame: Frame, slow: Bool = false) {
        guard frame.collectsRenderInfo || slow else { return }
        let reserved = lock.withLock {
            guard pendingRenderInfo < 4, captures[frame.captureID] != nil else { return false }
            pendingRenderInfo += 1
            return true
        }
        guard reserved else { return }
        // CIRenderTask is an immutable handle to already-enqueued CI work.
        let handle = RenderTaskHandle(task)
        collector.async { [self] in
            defer { lock.withLock { pendingRenderInfo -= 1 } }
            guard let info = try? handle.task.waitUntilCompleted() else { return }
            update(frame) {
                $0.compileMS = info.kernelCompileTime * 1_000
                $0.executionMS = info.kernelExecutionTime * 1_000
                $0.passes = info.passCount
                $0.pixels = info.pixelsProcessed
            }
        }
    }

    private final class RenderTaskHandle: @unchecked Sendable {
        let task: CIRenderTask
        init(_ task: CIRenderTask) { self.task = task }
    }

    private func report(_ id: UInt64) {
        guard let capture = lock.withLock({ captures.removeValue(forKey: id) }) else { return }
        let samples = capture.measurements
        let shown = samples.compactMap(\.presentedAt).sorted()
        let intervals = zip(shown.dropFirst(), shown).map { ($0 - $1) * 1_000 }
        func stats(_ values: [Double]) -> [String: Double] {
            guard !values.isEmpty else { return [:] }
            let sorted = values.sorted()
            return ["count": Double(values.count), "mean": values.reduce(0, +) / Double(values.count),
                    "p95": sorted[min(Int(Double(sorted.count - 1) * 0.95), sorted.count - 1)],
                    "max": sorted.last!]
        }
        let span = (shown.last ?? 0) - (shown.first ?? 0)
        let report: [String: Any] = [
            "capture": id, "epoch": capture.epoch, "previewBudgetFPS": PreviewAnimationCadence.framesPerSecond,
            "outputStart": samples.first?.outputTime ?? 0, "outputEnd": samples.last?.outputTime ?? 0,
            "ticks": samples.count, "submitted": samples.filter(\.submitted).count,
            "skipped": samples.filter(\.skipped).count,
            "unconfirmed": samples.filter { $0.submitted && !$0.skipped && $0.presentedAt == nil }.count,
            "actuallyPresented": shown.count, "failed": samples.filter(\.failed).count,
            "presentedFPS": span > 0 ? Double(max(shown.count - 1, 0)) / span : 0,
            "displayIntervalMS": stats(intervals),
            "deadlineDelayMS": stats(samples.compactMap { s in s.presentedAt.map { max($0 - s.target, 0) * 1_000 } }),
            "sceneEvaluationMS": stats(samples.map(\.evaluationMS))
        ]
        // Unified logging can truncate a single long JSON interpolation.
        // Keep the display counts and their denominator in one short record.
        let pipeline: [String: Any] = [
            "capture": id, "epoch": capture.epoch,
            "renderQueueWaitMS": stats(samples.compactMap(\.queueMS)),
            "ciGraphCPU_MS": stats(samples.compactMap(\.graphMS)),
            "drawableWaitMS": stats(samples.compactMap(\.drawableWaitMS)),
            "ciEncodeCPU_MS": stats(samples.compactMap(\.encodeMS)),
        ]
        let kernels: [String: Any] = [
            "capture": id, "epoch": capture.epoch,
            "ciKernelCompileMS": stats(samples.compactMap(\.compileMS)),
            "ciKernelExecutionMS": stats(samples.compactMap(\.executionMS)),
            "ciPasses": stats(samples.compactMap(\.passes).map(Double.init)),
            "ciPixelsProcessed": stats(samples.compactMap(\.pixels).map(Double.init)),
        ]
        // Render-task timings are sampled. Only positive presentation times
        // count as visible base frames; the cursor is on a separate layer.
        func log(_ name: String, _ payload: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
                  let text = String(data: data, encoding: .utf8) else { return }
            Self.logger.notice("preview \(name, privacy: .public): \(text, privacy: .public)")
        }
        log("measurement", report)
        log("pipeline", pipeline)
        log("kernels", kernels)
        // Keep an outlier tied to its media time. Averages conceal cold
        // compilation, which can be missed by the periodic kernel samples.
        if let spike = samples.max(by: { ($0.encodeMS ?? 0) < ($1.encodeMS ?? 0) }),
           let cost = spike.encodeMS, cost >= 40 {
            log("slow", ["capture": id, "output": spike.outputTime, "encodeMS": cost,
                         "compileMS": spike.compileMS ?? -1, "executionMS": spike.executionMS ?? -1,
                         "layers": spike.motions.count, "opaque": spike.motions.filter(\.opaque).count])
        }
        let visible = samples.filter { $0.presentedAt != nil }.sorted { $0.presentedAt! < $1.presentedAt! }
        log("source", ["capture": id, "videoFrameChanges": Set(visible.compactMap(\.screenRevision)).count,
                       "clockErrorMS": stats(visible.compactMap(\.clockErrorMS))])
        // Count the HTML time samples on actual drawables. Metal can present
        // a new composite while the web layer still shows an older sample.
        let targets = Set(samples.flatMap { $0.motions.map(\.target) })
        for (slot, target) in targets.enumerated() {
            let samplesForTarget = samples.filter { $0.motions.contains { $0.target == target } }
            var previous: Int?
            var updates: [Double] = []
            var lag: [Double] = []
            var repeats = 0
            var web: [Double] = []
            var replay: [Double] = []
            var rasterWidth = 0
            var opaque = 0
            for record in visible {
                guard let m = record.motions.first(where: { $0.target == target }), let index = m.sampled else { continue }
                if previous == index {
                    repeats += 1
                } else {
                    updates.append(record.presentedAt!)
                    rasterWidth = max(rasterWidth, m.raster ?? 0)
                    if let ms = m.preparationMS {
                        if m.replay { replay.append(ms) } else { web.append(ms) }
                    }
                }
                if m.opaque { opaque += 1 }
                previous = index
                lag.append(Double(m.requested - index))
            }
            let gaps = zip(updates.dropFirst(), updates).map { ($0 - $1) * 1_000 }
            let seconds = (samplesForTarget.last?.target ?? 0) - (samplesForTarget.first?.target ?? 0)
            let width = samplesForTarget.first?.motions.first(where: { $0.target == target })?.width ?? 0
            log("motion", ["capture": id, "layer": slot, "width": width,
                "start": samplesForTarget.first?.outputTime ?? 0, "ticks": samplesForTarget.count,
                "updates": updates.count, "repeats": repeats, "lagFrames": stats(lag),
                "updatesFPS": seconds > 0 ? Double(max(updates.count - 1, 0)) / seconds : 0,
                "intervalMS": stats(gaps)])
            log("preparation", ["capture": id, "layer": slot, "raster": rasterWidth, "opaque": opaque,
                                "webMS": stats(web), "replayMS": stats(replay)])
        }
    }
}
