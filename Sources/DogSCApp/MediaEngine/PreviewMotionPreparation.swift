import AVFoundation
import Foundation
import RecorderCore

/// Only the foreground HTML clip (or the first approaching cut) may run
/// ahead. Times here are on the page's clock, including trims and speed.
struct PreviewMotionRun: Equatable, Sendable {
    let endFrame: Int  // exclusive
    let playing: Bool
    let rate: Double

    init?(end: TimeInterval?, playing: Bool, rate: Double = 1) {
        guard let end, end.isFinite, end > 0, rate.isFinite, rate > 0,
              let frame = Int(exactly: ceil(end * Double(PreviewAnimationCadence.framesPerSecond) - 1e-6)),
              frame > 0 else { return nil }
        self.endFrame = frame
        self.playing = playing
        self.rate = rate
    }
}

/// Page load and replay decoding are not representative of painting cost.
/// Estimate the number of concurrent snapshots needed to supply one frame
/// per tick, leaving time for uneven paint costs and the Metal handoff.
struct PreviewMotionPace {
    static let workerLimit = max(2, min(8, ProcessInfo.processInfo.activeProcessorCount * 2 / 3,
                                        Int(ProcessInfo.processInfo.physicalMemory / (1_536 * 1_024 * 1_024))))
    private var averageMS: Double = 0
    private var sampled = 0
    private(set) var capacity = 0
    private(set) var overBudget = false
    var needsExtendedBuffer: Bool { capacity > 0 }

    mutating func record(_ milliseconds: Double) {
        guard milliseconds.isFinite, milliseconds > 0 else { return }
        let value = min(milliseconds, 300)
        sampled += 1
        averageMS += (value - averageMS) / Double(min(sampled, 8))
        let tickMS = 1_000 / Double(PreviewAnimationCadence.framesPerSecond)
        // When even all pages together fall behind, spend the replay
        // prefix on lookahead. Use separate thresholds to avoid oscillation.
        if sampled >= 6 {
            let limit = Double(Self.workerLimit) * tickMS
            overBudget = averageMS > limit * (overBudget ? 1 : 1.25)
        }
        if (sampled >= 3 && averageMS > 2 * tickMS) || (sampled >= 2 && averageMS > 3 * tickMS) {
            capacity = PreviewAnimationCadence.framesPerSecond
        } else if sampled >= 4, averageMS > tickMS * 1.25 {
            // A moderately costly opening can get through the first few
            // frames on two pages, then stall when the idle cache runs out.
            capacity = max(capacity, PreviewAnimationCadence.framesPerSecond / 2)
        }
    }

    /// Keep the same CSS layout and clip clock when a full-viewport page
    /// outruns the available WebKit workers. Only the moving raster shrinks.
    static func playbackSize(for size: CGSize) -> CGSize {
        let viewport = HTMLMotionRenderer.viewport(for: size)
        let pixels = viewport.width * viewport.height
        let scale = min(1, sqrt(CGFloat(1_600 * 900) / pixels))
        let width = max(2, (viewport.width * scale / 2).rounded(.down) * 2)
        guard width < size.width else { return size }
        let sample = CGSize(width: width, height: width * viewport.height / viewport.width)
        return HTMLMotionRenderer.viewport(for: sample) == viewport ? sample : size
    }

    var workers: Int {
        guard needsExtendedBuffer else { return 2 }
        let perWorkerMS = 1_000 / Double(PreviewAnimationCadence.framesPerSecond) * 0.7
        return min(Self.workerLimit, max(2, Int(ceil(averageMS / perWorkerMS))))
    }

    /// When playback has overtaken WebKit, aim for the first sample that
    /// can still make its deadline. Allow for uneven work across the pages,
    /// but always leave half of the window available for parallel requests.
    func deliveryOffset(rate: Double, window: Int) -> Int {
        guard needsExtendedBuffer, window > 1 else { return 0 }
        let fps = Double(PreviewAnimationCadence.framesPerSecond)
        let estimated = ceil((averageMS / 1_000 + 0.1) * fps * rate)
        return Int(min(estimated, overBudget ? 24 : 16, Double(window / 2)))
    }
}

struct PreviewMotionInput: Sendable {
    let target: MotionElementTarget
    let path: String
    let properties: [String: AnimationPropertyValue]
    let edits: [String: MotionElementEdit]
    let time: TimeInterval
    let size: CGSize
    var playbackRate: Double = 1
    var sharedOverlays: [UUID] = []

    /// Duplicated layers can differ in position, width and opacity. Those
    /// belong to composition, not WebKit. Only share identical page samples.
    private struct SampleKey: Hashable {
        let input: PreviewMotionInput

        func hash(into hasher: inout Hasher) {
            hasher.combine(input.path)
            hasher.combine(input.time)
            hasher.combine(input.playbackRate)
            hasher.combine(input.properties.count)
            hasher.combine(input.edits.count)
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            let a = lhs.input, b = rhs.input
            return a.path == b.path && a.time == b.time && a.playbackRate == b.playbackRate
                && a.properties == b.properties && a.edits == b.edits
                && HTMLMotionRenderer.viewport(for: a.size) == HTMLMotionRenderer.viewport(for: b.size)
        }
    }

    static func sharingSamples(_ inputs: [Self]) -> [Self] {
        guard inputs.count > 1 else { return inputs }
        var indices: [SampleKey: Int] = [:]
        var result: [Self] = []
        for input in inputs {
            guard case let .overlay(id) = input.target else { result.append(input); continue }
            let key = SampleKey(input: input)
            if let index = indices[key] {
                if input.size.width > result[index].size.width, case let .overlay(previous) = result[index].target {
                    var larger = input
                    larger.sharedOverlays = result[index].sharedOverlays
                    larger.sharedOverlays.append(previous)
                    result[index] = larger
                } else {
                    result[index].sharedOverlays.append(id)
                }
            } else {
                indices[key] = result.count
                result.append(input)
            }
        }
        return result
    }

    var demand: PreviewMotionBudget.Demand {
        .init(target: target, bytes: Int(max(1, (size.width * size.height * 4).rounded(.up))))
    }
}

/// Reserve visible pixels first, followed by one forward frame per playing
/// layer. Upcoming clips may warm only their first frame. The allowance
/// controls lookahead, never resolution or the minimum live composite.
enum PreviewMotionBudget {
    struct Demand {
        let target: MotionElementTarget
        let bytes: Int
        var measuredBytes: Int? = nil

        var cost: Int {
            guard let measuredBytes, measuredBytes > 0 else { return bytes }
            return measuredBytes
        }
    }
    static let allowance = 128 * 1_024 * 1_024

    /// Always leave room for an exact paused frame. The other slots may
    /// be much cheaper, particularly on displays using wide-color stills.
    static func mixedFrameCount(budget: Int, originalBytes: Int, originals: Int, playbackBytes: Int) -> Int {
        let slots = max(1, budget / originalBytes)
        guard originals <= slots else { return min(12, slots) }
        let retained = max(1, originals)
        return min(12, retained + max(0, budget - retained * originalBytes) / playbackBytes)
    }

    // Extra pages and idle work depend on power and temperature.
    // A visible frame always gets its normal resolution and playback budget.
    static func canPrefetch(thermalState: ProcessInfo.ThermalState, lowPower: Bool) -> Bool {
        thermalState == .nominal && !lowPower
    }

    static func allocate(live: [Demand], upcoming: [Demand], pointerPreview: Bool = false) -> [MotionElementTarget: Int] {
        var result: [MotionElementTarget: Int] = [:]
        // A 5K canvas can host 1080p bitmap pages alongside native 5K
        // text. Reuse the space reserved for the visible bitmaps once
        // measured. Never raise the reservation beyond the original live
        // minimum, and cap extra lookahead at 16 MiB above the normal pool.
        let reserved = live.reduce(0) { $0 + $1.bytes }
        var remaining = max(allowance, min(reserved, allowance + 16 * 1_024 * 1_024))
        for item in live where result[item.target] == nil {
            let cost = pointerPreview ? item.bytes : item.cost
            result[item.target] = cost
            remaining = max(0, remaining - cost)
        }
        if pointerPreview { return result }
        func advance() -> Bool {
            var advanced = false
            for item in live where item.cost <= remaining {
                result[item.target, default: 0] += item.cost
                remaining -= item.cost
                advanced = true
            }
            return advanced
        }
        _ = advance()
        for item in upcoming where result[item.target] == nil && item.bytes <= remaining {
            result[item.target] = item.bytes
            remaining -= item.bytes
        }
        for _ in 2..<12 {
            if !advance() { break }
        }
        return result
    }
}

struct PreviewMotionLookup: Sendable {
    let surfaceWidth: CGFloat

    /// Match the compositor's source crop, aspect and pixel rounding. A
    /// 16:9 canvas can contain a taller HTML page, cropped at both edges.
    static func openingSize(project: RecorderProject, at time: TimeInterval,
                            primary: CGSize?, source: URL?, canvasSource: CGSize?) async -> CGSize {
        var original = primary
        if original == nil, let source {
            original = try? await TimelinePreviewCompositionLoader.loadTrack(
                at: source, mediaType: .video, role: "屏幕").displaySize
        }
        let screen = original ?? CGSize(width: 1920, height: 1080)
        let canvas = canvasSource ?? screen
        let pixels = project.canvas.pixelDimensions(resolution: .source, sourcePixelSize:
            CanvasDimensions(width: Int(canvas.width.rounded()), height: Int(canvas.height.rounded())))
        let aspect = project.timeline.insertedMedia(atOutputTime: time)?.sourceAspectRatio
            ?? screen.width / max(1, screen.height)
        let scene = FrameSceneEvaluator.scene(project: project, time: time,
            canvasSize: .init(width: Double(pixels.width), height: Double(pixels.height)),
            sourceAspectRatio: aspect)
        return HTMLMotion.insertedPixelSize(scene)
    }

    func inputs(for scene: FrameScene, segmentID: UUID?) -> [PreviewMotionInput] {
        let canvasWidth = max(CGFloat(scene.canvasSize.width), 1)
        let scale = surfaceWidth > 0 ? min(surfaceWidth / canvasWidth, 1) : 1
        var inputs: [PreviewMotionInput] = []
        if let motion = scene.insertedMotion, let segmentID {
            let full = HTMLMotion.insertedPixelSize(scene)
            // Round only the capture width. Preserve the export aspect
            // through both preview sizes so CSS breakpoints cannot move.
            let width = max((full.width * scale).rounded(), 2)
            let size = CGSize(width: width, height: max(width * full.height / full.width, 2))
            inputs.append(.init(target: .mainTrack(segmentID), path: motion.sourcePath, properties: motion.properties,
                                edits: motion.elementEdits, time: motion.localTime, size: size,
                                playbackRate: motion.playbackRate))
        }
        for animation in scene.animations {
            let width = max((canvasWidth * CGFloat(animation.width) * scale).rounded(), 2)
            // Keep the canvas aspect until WebKit rounds the CSS viewport.
            // Rounding twice changes the layout by a pixel between scales.
            let size = CGSize(width: width, height: max(width * CGFloat(scene.canvasSize.height) / canvasWidth, 2))
            inputs.append(.init(target: .overlay(animation.id), path: animation.sourcePath, properties: animation.properties,
                                edits: animation.elementEdits, time: animation.localTime, size: size,
                                playbackRate: animation.playbackRate))
        }
        return inputs
    }

    /// The list is sorted when the playback plan changes. Seek directly to
    /// the first future cut, then evaluate each distinct start at most once.
    static func nextStarts(_ motionStarts: [PreviewMotionStart], at time: TimeInterval) -> ArraySlice<PreviewMotionStart> {
        var low = 0, high = motionStarts.count
        while low < high {
            let mid = low + (high - low) / 2
            if motionStarts[mid].time <= time { low = mid + 1 } else { high = mid }
        }
        return motionStarts[low...].prefix(while: { $0.time <= time + 2 })
    }

    func upcoming(_ motionStarts: ArraySlice<PreviewMotionStart>, excluding live: Set<MotionElementTarget>,
                  mediaGeneration: UInt64, discontinuityID: UInt64,
                  provider: SharedPreviewPlaybackFrameProvider) -> [(start: TimeInterval, input: PreviewMotionInput)] {
        var low = motionStarts.startIndex
        var seen = live
        var upcoming: [(TimeInterval, PreviewMotionInput)] = []
        for _ in 0..<3 {
            guard !Task.isCancelled, low < motionStarts.endIndex else { break }
            let start = motionStarts[low].time
            var segmentID: UUID?
            while low < motionStarts.endIndex, motionStarts[low].time == start {
                segmentID = motionStarts[low].segmentID ?? segmentID
                low += 1
            }
            let tick = EditorPlaybackRenderTick(mediaGeneration: mediaGeneration,
                discontinuityID: discontinuityID, outputTime: start,
                itemTime: .zero, cameraIsAvailable: false, isPlaying: true)
            let scene = provider(tick).semanticScene
            let future = inputs(for: scene, segmentID: segmentID).filter { seen.insert($0.target).inserted }
            for input in PreviewMotionInput.sharingSamples(future) {
                upcoming.append((start, input))
                if upcoming.count == 3 { return upcoming }
            }
        }
        return upcoming
    }
}
