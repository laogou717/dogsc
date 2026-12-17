import Foundation

/// Background treatment is independent of the two images' animation opacity.
/// Joined hidden-screen stickers must keep suppression at one throughout the
/// handoff, even while both images are translucent or travelling off-canvas.
public struct FrameStickerBackdropScene: Equatable, Sendable {
    public var screenSuppression: Double = 0
    public var cameraSuppression: Double = 0
    public var screenBlur: Double = 0
    public var cameraBlur: Double = 0

    public init() {}

    init(stickers: [FrameStickerScene]) {
        for sticker in stickers {
            var treatment = Self()
            treatment.screenSuppression = sticker.hidesScreen ? sticker.transitionProgress : 0
            treatment.cameraSuppression = sticker.hidesCamera ? sticker.transitionProgress : 0
            treatment.screenBlur = sticker.hidesScreen ? 0 : sticker.backdropBlur
            treatment.cameraBlur = sticker.backdropBlurIncludesCamera ? sticker.backdropBlur : 0
            merge(treatment)
        }
    }

    init(clip: StickerClip, visibility: Double) {
        screenSuppression = clip.hidesScreen ? visibility : 0
        cameraSuppression = clip.hidesCamera ? visibility : 0
        screenBlur = clip.hidesScreen ? 0 : max(clip.backdropBlur, 0) * visibility
        cameraBlur = clip.backdropBlurIncludesCamera
            ? max(clip.backdropBlur, 0) * visibility : 0
    }

    mutating func merge(_ other: Self) {
        screenSuppression = max(screenSuppression, other.screenSuppression)
        cameraSuppression = max(cameraSuppression, other.cameraSuppression)
        screenBlur = max(screenBlur, other.screenBlur)
        cameraBlur = max(cameraBlur, other.cameraBlur)
    }

    func interpolated(to other: Self, progress: Double) -> Self {
        var result = Self()
        result.screenSuppression = screenSuppression
            + (other.screenSuppression - screenSuppression) * progress
        result.cameraSuppression = cameraSuppression
            + (other.cameraSuppression - cameraSuppression) * progress
        result.screenBlur = screenBlur + (other.screenBlur - screenBlur) * progress
        result.cameraBlur = cameraBlur + (other.cameraBlur - cameraBlur) * progress
        return result
    }
}

/// Prepared once per sticker edit, then shared by paused preview, playback and
/// export. Only numerical endpoint noise counts as adjacency, never a frame-
/// sized gap. Crossing stickers keep their individual motion, but bridge any
/// backdrop treatment both request. Authored timings and layers stay unchanged.
public struct StickerTransitionTrack: Equatable, Sendable {
    private static let endpointTolerance = 0.000_000_1

    private struct Entry: Equatable, Sendable {
        let sourceIndex: Int
        let clip: StickerClip
        let enterDuration: TimeInterval
        let exitDuration: TimeInterval
        var entryJoin: Int?
        var exitJoin: Int?

        var joinEnterDuration: TimeInterval {
            clip.animation == .none ? 0 : enterDuration
        }

        var joinExitDuration: TimeInterval {
            (clip.exitAnimation ?? clip.animation.automaticExit) == .none ? 0 : exitDuration
        }

        init(_ clip: StickerClip, sourceIndex: Int) {
            self.sourceIndex = sourceIndex
            self.clip = clip
            let enter = max(clip.enterDuration, 0)
            let exit = max(clip.exitDuration, 0)
            let total = enter + exit
            let scale = total > clip.timing.duration && total > 0
                ? clip.timing.duration / total : 1
            enterDuration = enter * scale
            exitDuration = exit * scale
        }
    }

    private struct Endpoint {
        let time: TimeInterval
        let index: Int
        let isStart: Bool
    }

    private struct Join: Equatable, Sendable {
        let start: TimeInterval
        let end: TimeInterval
        let outgoingBackdrop: FrameStickerBackdropScene
        let incomingBackdrop: FrameStickerBackdropScene
        let curve: ElementMotionCurve

        func contains(_ time: TimeInterval) -> Bool { time >= start && time < end }

        func progress(at time: TimeInterval) -> Double {
            guard end > start else { return time >= end ? 1 : 0 }
            return min(max((time - start) / (end - start), 0), 1)
        }
    }

    private struct BackdropBridge: Equatable, Sendable {
        let start: TimeInterval
        let end: TimeInterval
        let treatment: FrameStickerBackdropScene
    }

    struct Sample {
        let clip: StickerClip
        let visibility: Double
        let preset: StickerAnimationPreset
        let progress: Double
    }

    private let entries: [Entry]
    private var joins: [Join] = []
    private var backdropBridges: [BackdropBridge] = []

    private let imageTimes: OverlayPlaybackIndex.Intervals
    private let joinTimes: OverlayPlaybackIndex.Intervals
    private let bridgeTimes: OverlayPlaybackIndex.Intervals
    let hasOpeningSticker: Bool

    public init(_ clips: [StickerClip]) {
        hasOpeningSticker = clips.contains {
            $0.timing.startTime <= 0.000_1 && $0.timing.endTime > 0.000_1
        }
        var entries = clips.indices.filter {
            let timing = clips[$0].timing
            return timing.startTime.isFinite && timing.duration.isFinite && timing.duration > 0
        }.sorted {
            let a = clips[$0], b = clips[$1]
            return a.layerIndex == b.layerIndex
                ? a.id.uuidString < b.id.uuidString : a.layerIndex < b.layerIndex
        }.map { Entry(clips[$0], sourceIndex: $0) }
        let endpoints = entries.indices.flatMap { index in
            [Endpoint(time: entries[index].clip.timing.startTime, index: index, isStart: true),
             Endpoint(time: entries[index].clip.timing.endTime, index: index, isStart: false)]
        }.sorted { $0.time < $1.time }
        var cursor = 0
        while cursor < endpoints.count {
            let boundary = endpoints[cursor].time
            var outgoing: [Int] = []
            var incoming: [Int] = []
            repeat {
                let endpoint = endpoints[cursor]
                if endpoint.isStart { incoming.append(endpoint.index) }
                else { outgoing.append(endpoint.index) }
                cursor += 1
            } while cursor < endpoints.count
                && endpoints[cursor].time - boundary <= Self.endpointTolerance
            // A very short sticker must not connect its own start and end.
            let shared = Set(outgoing).intersection(incoming)
            outgoing.removeAll { shared.contains($0) }
            incoming.removeAll { shared.contains($0) }
            guard !outgoing.isEmpty, !incoming.isEmpty else { continue }
            // Each side stays inside every participant's allocated transition
            // budget. This also prevents adjacent handoffs from overlapping on
            // a short middle sticker or a group of simultaneous layers.
            let before = outgoing.map { entries[$0].joinExitDuration }.min() ?? 0
            let after = incoming.map { entries[$0].joinEnterDuration }.min() ?? 0
            var outgoingBackdrop = FrameStickerBackdropScene()
            var incomingBackdrop = FrameStickerBackdropScene()
            for index in outgoing {
                outgoingBackdrop.merge(.init(clip: entries[index].clip, visibility: 1))
            }
            for index in incoming {
                incomingBackdrop.merge(.init(clip: entries[index].clip, visibility: 1))
            }
            let joinIndex = joins.count
            joins.append(Join(
                start: (outgoing.map { entries[$0].clip.timing.endTime }.min() ?? boundary) - before,
                end: (incoming.map { entries[$0].clip.timing.startTime }.max() ?? boundary) + after,
                outgoingBackdrop: outgoingBackdrop,
                incomingBackdrop: incomingBackdrop,
                curve: entries[incoming.max() ?? incoming[0]].clip.animationCurve
            ))
            for index in outgoing { entries[index].exitJoin = joinIndex }
            for index in incoming { entries[index].entryJoin = joinIndex }
        }
        // A short overlap can leave both stickers inside their independent
        // fades, so max(visibility) alone briefly reveals the recording. Keep
        // only their shared treatment at full strength from the outgoing
        // exit's start until the incoming entry settles. Unlike adjacency,
        // this must not retime either image or change its stacking order.
        let ordered = entries.indices.sorted {
            let lhs = entries[$0].clip.timing, rhs = entries[$1].clip.timing
            return lhs.startTime == rhs.startTime
                ? lhs.endTime < rhs.endTime : lhs.startTime < rhs.startTime
        }
        for (offset, outgoingIndex) in ordered.enumerated() {
            let outgoing = entries[outgoingIndex]
            for incomingIndex in ordered.dropFirst(offset + 1) {
                let incoming = entries[incomingIndex]
                guard incoming.clip.timing.startTime
                        < outgoing.clip.timing.endTime - Self.endpointTolerance else { break }
                // A contained sticker does not replace its enclosing sticker.
                guard incoming.clip.timing.endTime > outgoing.clip.timing.endTime else { continue }
                let start = outgoing.clip.timing.endTime - outgoing.joinExitDuration
                let end = incoming.clip.timing.startTime + incoming.joinEnterDuration
                guard end > start else { continue }
                let from = FrameStickerBackdropScene(clip: outgoing.clip, visibility: 1)
                let to = FrameStickerBackdropScene(clip: incoming.clip, visibility: 1)
                var treatment = FrameStickerBackdropScene()
                treatment.screenSuppression = min(from.screenSuppression, to.screenSuppression)
                treatment.cameraSuppression = min(from.cameraSuppression, to.cameraSuppression)
                treatment.screenBlur = min(from.screenBlur, to.screenBlur)
                treatment.cameraBlur = min(from.cameraBlur, to.cameraBlur)
                if treatment != FrameStickerBackdropScene() {
                    backdropBridges.append(BackdropBridge(start: start, end: end, treatment: treatment))
                }
            }
        }

        self.entries = entries
        // Either participant can draw across a cut. Index the entire handoff,
        // retaining the exact visibility test in sample for endpoint tolerance.
        let handoffs = joins
        imageTimes = .init(entries, start: { entry in
            let start = entry.clip.timing.startTime
            return min(start, entry.entryJoin.map { handoffs[$0].start } ?? start)
        }, end: { entry in
            let end = entry.clip.timing.endTime
            return max(end, entry.exitJoin.map { handoffs[$0].end } ?? end)
        })
        joinTimes = .init(handoffs, start: { $0.start }, end: { $0.end })
        bridgeTimes = .init(backdropBridges, start: { $0.start }, end: { $0.end })
    }

    /// Indices into the same authored snapshot, not the sorted drawing order.
    /// A joined entrance already shows both images at the cut.
    public func initialFrameIndices(at time: TimeInterval, frameDuration: TimeInterval) -> [Int] {
        imageTimes.indices(from: time, through: time).compactMap { index in
            let entry = entries[index], timing = entry.clip.timing
            guard entry.entryJoin == nil, timing.contains(time),
                  time - timing.startTime <= frameDuration + 0.000_1 else { return nil }
            return entry.sourceIndex
        }
    }

    /// A handoff can draw either image beyond its own clip. Match the
    /// half-open visibility windows used by sample(at:suppressesInitialEntry:).
    public func imagePaths(overlapping range: MediaTimeRange) -> Set<String> {
        func overlaps(_ start: TimeInterval, _ end: TimeInterval) -> Bool {
            max(start, range.start) < min(end, range.end)
        }
        func overlapsJoin(_ index: Int?) -> Bool {
            guard let index else { return false }
            return overlaps(joins[index].start, joins[index].end)
        }
        return Set(entries.compactMap { entry in
            let timing = entry.clip.timing
            guard overlaps(timing.startTime, timing.endTime)
                || overlapsJoin(entry.entryJoin) || overlapsJoin(entry.exitJoin) else { return nil }
            return entry.clip.relativePath
        })
    }

    public func hasJoinedEntry(_ id: UUID) -> Bool {
        entries.contains { $0.clip.id == id && $0.entryJoin != nil }
    }

    func sample(
        at time: TimeInterval,
        suppressesInitialEntry: Bool
    ) -> (stickers: [Sample], backdrop: FrameStickerBackdropScene) {
        var backdrop = FrameStickerBackdropScene()
        for index in bridgeTimes.indices(from: time, through: time) {
            backdrop.merge(backdropBridges[index].treatment)
        }
        for index in joinTimes.indices(from: time, through: time) {
            let join = joins[index]
            backdrop.merge(join.outgoingBackdrop.interpolated(
                to: join.incomingBackdrop,
                progress: ElementMotionEvaluator.progress(join.progress(at: time), curve: join.curve)
            ))
        }
        let stickers: [Sample] = imageTimes.indices(from: time, through: time).compactMap { index in
            let entry = entries[index]
            let clip = entry.clip
            let entryJoin = entry.entryJoin.map { joins[$0] }
            let exitJoin = entry.exitJoin.map { joins[$0] }
            let joinedEntryIsActive = entryJoin?.contains(time) ?? false
            let joinedExitIsActive = exitJoin?.contains(time) ?? false
            guard clip.timing.contains(time) || joinedEntryIsActive || joinedExitIsActive
            else { return nil }
            let localTime = max(time - clip.timing.startTime, 0)
            let remaining = max(clip.timing.endTime - time, 0)
            let suppressesEntry = suppressesInitialEntry && clip.timing.startTime <= 0.000_1
            let linearEnter = entryJoin?.progress(at: time) ?? (suppressesEntry ? 1 : (
                entry.enterDuration > 0 ? min(localTime / entry.enterDuration, 1) : 1
            ))
            let linearExit = exitJoin.map { 1 - $0.progress(at: time) } ?? (
                entry.exitDuration > 0 ? min(remaining / entry.exitDuration, 1) : 1
            )
            let enterProgress = ElementMotionEvaluator.progress(linearEnter, curve: clip.animationCurve)
            let exitProgress = ElementMotionEvaluator.progress(linearExit, curve: clip.animationCurve)
            let exitPreset = clip.exitAnimation ?? clip.animation.automaticExit
            let visibility = min(clip.animation == .none ? 1 : enterProgress,
                                 exitPreset == .none ? 1 : exitProgress)
            let isExiting = exitJoin.map { time >= $0.start } ?? (
                entry.exitDuration > 0 && remaining < entry.exitDuration
            )
            if !joinedEntryIsActive && !joinedExitIsActive {
                backdrop.merge(.init(clip: clip, visibility: visibility))
            }
            return Sample(clip: clip, visibility: visibility,
                          preset: isExiting ? exitPreset : clip.animation,
                          progress: isExiting ? exitProgress : enterProgress)
        }
        return (stickers, backdrop)
    }
}
