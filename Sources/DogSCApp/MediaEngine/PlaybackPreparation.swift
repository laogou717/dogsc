import CoreVideo
import Foundation
import os
import RecorderCore

/// One review pass, scoped to a single transport and immutable export snapshot.
/// The export renderer owns the exact output clock. It can lend completed
/// surfaces to the monitor, never the other way around: AVPlayer can repeat a
/// source frame, drop one or display at a lower resolution.
final class PlaybackPreparation: Sendable {
    let load = PreviewFrameLoad()
    private let writerWake = DispatchSemaphore(value: 0)
    let revision: UInt64
    let generation: UInt64
    let timing: UInt64
    let discontinuity: UInt64
    let fps: Int

    init(revision: UInt64, generation: UInt64, timing: UInt64, discontinuity: UInt64, fps: Int) {
        self.revision = revision
        self.generation = generation
        self.timing = timing
        self.discontinuity = discontinuity
        self.fps = fps
    }

    /// Both consumers read the surface. No pixel copy, mapping, or GPU fence
    /// on the display queue. Only offer a surface once its GPU task finished.
    struct Picture: @unchecked Sendable {
        let buffer: CVPixelBuffer
        let time: Double
        let cueID: UUID?
        let color: FrameColorContract
    }

    private struct State: Sendable {
        var position: Double?
        var raster: CompositionSize?
        var pictures: [Picture] = []
        var retired = false
        var waiting = false
        var lead = 0.085
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var position: Double? { state.withLock { $0.position } }
    var sharedFrames: Int { load.sharedFrames }
    var limit: Double? { state.withLock { value in value.position.map { $0 + value.lead } } }

    func canDisplay(width: Double, height: Double) -> Bool {
        state.withLock { fits($0.raster, width: width, height: height) }
    }

    /// These layers have independent seek/transition clocks. Even a tick
    /// inside a single video frame can cross an overlay's start or end.
    static func canShare(_ scene: FrameScene) -> Bool {
        scene.animations.isEmpty && scene.insertedMotion == nil &&
            scene.videos.isEmpty && scene.stickers.isEmpty
    }

    private func fits(_ raster: CompositionSize?, width: Double, height: Double) -> Bool {
        guard fps >= 60, let raster else { return false }
        return width >= raster.width && height >= raster.height
            && abs(width * raster.height / height - raster.width) <= 1
    }

    func stop() {
        state.withLock {
            $0.retired = true
            $0.position = nil
            $0.pictures.removeAll()
            if $0.waiting { $0.waiting = false; writerWake.signal() }
        }
    }

    /// Called only by the serial picture writer. A missing tick cannot keep
    /// the writer asleep through a cancellation or another interaction.
    func waitForDisplay(upTo delay: Double) {
        state.withLock { $0.waiting = true }
        _ = writerWake.wait(timeout: .now() + delay)
        state.withLock { $0.waiting = false }
    }

    // Limit both the producer lead and resident surfaces. A 30 fps export
    // never reduces the independently clocked 60 Hz monitor to 30 fps.
    private static let maxBytes = 96 * 1024 * 1024

    func offer(_ picture: Picture) {
        guard fps >= 60 else { return }
        let buffer = picture.buffer
        let capacity = min(6, Self.maxBytes / max(CVPixelBufferGetDataSize(buffer), 1))
        guard capacity > 0 else { return }
        let width = Double(CVPixelBufferGetWidth(buffer))
        let height = Double(CVPixelBufferGetHeight(buffer))
        state.withLock { value in
            guard !value.retired, let position = value.position, fits(value.raster, width: width, height: height) else { return }
            // Leave room for the current frame in the ring, even on a 5K or
            // 8K surface where the memory cap is tighter than six frames.
            value.lead = Double(capacity - 1) / Double(fps)
            guard picture.time >= position - 1 / Double(fps), picture.time <= position + value.lead else { return }
            while value.pictures.count >= capacity { value.pictures.removeFirst() }
            value.pictures.append(picture)
        }
    }

    /// Never show a future frame, a previous cut, or the opposite side of a
    /// subtitle boundary. Keep the normal preview renderer hot on every miss.
    func sample(at time: Double, raster: CompositionSize, slice: TimelineMediaSlice?,
                cueID: UUID?, color: FrameColorContract, canShare: Bool) -> Picture? {
        // Utility timers can be deferred for tens of milliseconds. Use the
        // actual display beat to wake a waiting writer, never block on it.
        return state.withLock { value in
            guard !value.retired else { return nil }
            if value.raster != raster { value.pictures.removeAll(keepingCapacity: true) }
            value.raster = raster
            value.position = time
            if value.waiting { value.waiting = false; writerWake.signal() }
            value.pictures.removeAll { time - $0.time >= 1 / Double(fps) }
            guard canShare, let slice,
                  let picture = value.pictures.last(where: { $0.time <= time }),
                  picture.time >= slice.outputStart, time < slice.outputEnd,
                  picture.cueID == cueID, picture.color == color else { return nil }
            return picture
        }
    }
}
