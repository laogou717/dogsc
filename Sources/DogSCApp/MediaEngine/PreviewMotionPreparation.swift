import Foundation
import RecorderCore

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

    // Only optional stopped-playhead work depends on power and temperature.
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

    func inputs(for scene: FrameScene, segmentID: UUID?) -> [PreviewMotionInput] {
        let canvasWidth = max(CGFloat(scene.canvasSize.width), 1)
        let scale = surfaceWidth > 0 ? min(surfaceWidth / canvasWidth, 1) : 1
        var inputs: [PreviewMotionInput] = []
        if let motion = scene.insertedMotion, let segmentID {
            let full = HTMLMotion.insertedPixelSize(scene)
            let size = CGSize(width: max((full.width * scale).rounded(), 2),
                              height: max((full.height * scale).rounded(), 2))
            inputs.append(.init(target: .mainTrack(segmentID), path: motion.sourcePath, properties: motion.properties,
                                edits: motion.elementEdits, time: motion.localTime, size: size))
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
