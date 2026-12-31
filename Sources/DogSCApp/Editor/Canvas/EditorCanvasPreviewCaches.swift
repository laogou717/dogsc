import Foundation
import RecorderCore

@MainActor
final class EditorCanvasAspectCache {
    private struct Key: Equatable {
        let primary: TimelineMediaPlan
        let sequence: SourceSequence
        let geometry: [UUID: EditorRecordingGeometry]
        let hasPrimary: Bool
        let additional: [RecordingSource]
        let crop: NormalizedCrop
        let frame: ScreenFrameStyle
    }
    private var key: Key?
    private var value: RecordingAspectTransitions?
    private(set) var generation: UInt64 = 0

    func transitions(for project: RecorderProject, primary: TimelineMediaPlan?,
                     geometry: [UUID: EditorRecordingGeometry]) -> RecordingAspectTransitions? {
        guard let primary else { return nil }
        let next = Key(primary: primary, sequence: project.timeline.sourceSequence, geometry: geometry,
                       hasPrimary: project.media != nil, additional: project.additionalSources,
                       crop: project.canvas.crop, frame: project.canvas.screenFrame)
        if key == next { return value }
        key = next
        generation &+= 1
        let sources = project.sources
        let styles = project.segmentSceneStyles
        let crops = project.segmentCrops
        guard sources.count > 1 || !styles.isEmpty || !crops.isEmpty else {
            value = nil
            return nil
        }
        value = RecordingAspectTransitions(
            primary: primary,
            sourceAspectRatios: geometry.mapValues { Double($0.screenSize.width / max($0.screenSize.height, 1)) },
            crops: Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0.crop) }),
            frameStyles: Dictionary(uniqueKeysWithValues: sources.map {
                ($0.id, $0.screenAppearance?.screenFrame ?? project.canvas.screenFrame)
            }),
            segmentStyles: styles, segmentCrops: crops
        )
        return value
    }
}

struct EditorCanvasPlaybackTracks {
    let zoom: ZoomAnimationTrack
    let screenMotion: ScreenMotionTrack
    let cameraMotion: CameraMotionTrack
    let stickers: StickerTransitionTrack
    let overlays: OverlayPlaybackIndex
}

@MainActor
final class EditorCanvasPlaybackTrackCache {
    private var zoomClips: [ZoomAnimationClip]
    private var screenClips: [ScreenMotionClip]
    private var cameraClips: [CameraMotionClip]
    private var stickerClips: [StickerClip]
    private var zoomTrack: ZoomAnimationTrack
    private var outputDuration: TimeInterval?
    private var screenMotionTrack: ScreenMotionTrack
    private var cameraMotionTrack: CameraMotionTrack
    private var stickerTrack: StickerTransitionTrack
    private var overlays: OverlayPlaybackIndex

    init(project: RecorderProject) {
        zoomClips = project.zoomAnimations
        screenClips = project.timeline.screenMotionClips
        cameraClips = project.timeline.cameraMotionClips
        stickerClips = project.timeline.stickerClips
        zoomTrack = ZoomAnimationTrack(zoomClips)
        screenMotionTrack = ScreenMotionTrack(screenClips)
        cameraMotionTrack = CameraMotionTrack(cameraClips)
        stickerTrack = StickerTransitionTrack(stickerClips)
        overlays = OverlayPlaybackIndex(project.timeline)
    }

    func tracks(for project: RecorderProject, outputDuration: TimeInterval) -> EditorCanvasPlaybackTracks {
        if zoomClips != project.zoomAnimations || self.outputDuration != outputDuration {
            self.outputDuration = outputDuration
            zoomClips = project.zoomAnimations
            zoomTrack = ZoomAnimationTrack(zoomClips, outputDuration: outputDuration)
        }
        if screenClips != project.timeline.screenMotionClips {
            screenClips = project.timeline.screenMotionClips
            screenMotionTrack = ScreenMotionTrack(screenClips)
        }
        if cameraClips != project.timeline.cameraMotionClips {
            cameraClips = project.timeline.cameraMotionClips
            cameraMotionTrack = CameraMotionTrack(cameraClips)
        }
        if stickerClips != project.timeline.stickerClips {
            stickerClips = project.timeline.stickerClips
            stickerTrack = StickerTransitionTrack(stickerClips)
        }
        if !overlays.matches(project.timeline) { overlays = OverlayPlaybackIndex(project.timeline) }
        return EditorCanvasPlaybackTracks(
            zoom: zoomTrack,
            screenMotion: screenMotionTrack,
            cameraMotion: cameraMotionTrack,
            stickers: stickerTrack, overlays: overlays
        )
    }
}

@MainActor
final class EditorCanvasEffectPrewarmPlanCache {
    private struct Input: Equatable {
        let evaluation: CanvasPlaybackEvaluationContext
        let times: [TimeInterval]
    }
    private var input: Input?
    private var renderPlans: [FrameRenderPlan] = []

    func plans(
        around time: TimeInterval,
        using evaluation: CanvasPlaybackEvaluationContext
    ) -> [FrameRenderPlan] {
        let next = Input(evaluation: evaluation,
                         times: PreviewAnimationPreparation.prewarmTimes(around: time, using: evaluation))
        if input == next { return renderPlans }
        renderPlans = next.times.map { evaluation.frame(at: $0).renderPlan }
        input = next
        return renderPlans
    }
}

@MainActor
final class EditorCanvasCropSourceFrameCache {
    private struct Input: Equatable {
        let normalizedProject: RecorderProject
        let size: CGSize
        let sourceAspect: CGFloat
        let time: TimeInterval
    }

    private var input: Input?
    private var frame: SharedPreviewPlaybackFrame?

    func frame(
        normalizedProject: RecorderProject,
        size: CGSize,
        sourceAspect: CGFloat,
        time: TimeInterval = 0,
        build: () -> SharedPreviewPlaybackFrame
    ) -> SharedPreviewPlaybackFrame {
        let nextInput = Input(
            normalizedProject: normalizedProject,
            size: size,
            sourceAspect: sourceAspect,
            time: time
        )
        if input == nextInput, let frame {
            return frame
        }
        let nextFrame = build()
        input = nextInput
        frame = nextFrame
        return nextFrame
    }
}

@MainActor
final class EditorCanvasPlaybackPlanCache {
    struct Handle: Equatable, Sendable {
        fileprivate let generation: UInt64
        fileprivate let frameRate: Int
    }

    private struct Input: Equatable {
        let evaluation: CanvasPlaybackEvaluationContext
        let frameRange: ClosedRange<Int>
    }

    private struct IndexedFrame: Sendable {
        let index: Int
        let frame: SharedPreviewPlaybackFrame
    }

    private var input: Input?
    private var frames: [Int: SharedPreviewPlaybackFrame] = [:]
    private var preparationTask: Task<Void, Never>?
    private var generation: UInt64 = 0

    func prepare(
        around outputTime: TimeInterval,
        using evaluation: CanvasPlaybackEvaluationContext,
        isPlaying: Bool,
        isInteracting: Bool
    ) -> Handle? {
        let nextRange = Self.animationFrameRange(
            around: outputTime,
            evaluation: evaluation
        )
        let contextChanged = input?.evaluation != evaluation

        if contextChanged {
            invalidate()
        }

        if isPlaying || isInteracting {
            preparationTask?.cancel()
            preparationTask = nil
        }
        guard let nextRange else { return nil }
        let nextInput = Input(evaluation: evaluation, frameRange: nextRange)

        if isPlaying || isInteracting {
            guard input?.evaluation == evaluation, !frames.isEmpty else { return nil }
            return Handle(
                generation: generation,
                frameRate: PreviewAnimationCadence.framesPerSecond
            )
        }

        if input != nextInput || (preparationTask == nil && frames.count < nextInput.frameRange.count) {
            startPreparation(for: nextInput)
        }
        return Handle(
            generation: generation,
            frameRate: PreviewAnimationCadence.framesPerSecond
        )
    }

    func snapshot(handle: Handle?) -> [Int: SharedPreviewPlaybackFrame] {
        guard handle?.generation == generation else { return [:] }
        return frames
    }

    func invalidate() {
        generation &+= 1
        preparationTask?.cancel()
        preparationTask = nil
        input = nil
        frames.removeAll(keepingCapacity: false)
    }

    private func startPreparation(for nextInput: Input) {
        generation &+= 1
        let requestedGeneration = generation
        preparationTask?.cancel()
        if input != nextInput { frames.removeAll(keepingCapacity: true) }
        input = nextInput
        let completedIndices = Set(frames.keys)

        preparationTask = Task.detached(priority: .utility) { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(180))
            } catch {
                return
            }

            let frameRate = PreviewAnimationCadence.framesPerSecond
            var batch: [IndexedFrame] = []
            batch.reserveCapacity(8)

            for index in nextInput.frameRange {
                guard !Task.isCancelled else { return }
                guard !completedIndices.contains(index) else { continue }
                let time = Double(index) / Double(frameRate)
                batch.append(IndexedFrame(
                    index: index,
                    frame: nextInput.evaluation.frame(at: time)
                ))

                if batch.count == 8 {
                    await self?.install(
                        batch,
                        requestedGeneration: requestedGeneration,
                        expectedInput: nextInput
                    )
                    batch.removeAll(keepingCapacity: true)
                    await Task.yield()
                }
            }

            if !batch.isEmpty, !Task.isCancelled {
                await self?.install(
                    batch,
                    requestedGeneration: requestedGeneration,
                    expectedInput: nextInput
                )
            }
            await self?.finishPreparation(
                requestedGeneration: requestedGeneration,
                expectedInput: nextInput
            )
        }
    }

    private func install(
        _ batch: [IndexedFrame],
        requestedGeneration: UInt64,
        expectedInput: Input
    ) {
        guard generation == requestedGeneration,
              input == expectedInput else { return }
        for entry in batch {
            frames[entry.index] = entry.frame
        }
    }

    private func finishPreparation(
        requestedGeneration: UInt64,
        expectedInput: Input
    ) {
        guard generation == requestedGeneration,
              input == expectedInput else { return }
        preparationTask = nil
    }

    private static func animationFrameRange(
        around requestedTime: TimeInterval,
        evaluation: CanvasPlaybackEvaluationContext
    ) -> ClosedRange<Int>? {
        let duration = max(evaluation.outputDuration, 0)
        guard duration > 0 else { return nil }
        let now = min(max(requestedTime.isFinite ? requestedTime : 0, 0), duration)
        let horizonEnd = min(now + 8, duration)

        let intervals = PreviewAnimationPreparation.intervals(using: evaluation)

        guard let interval = intervals.lazy
            .filter({ $0.end > now && $0.start <= horizonEnd })
            .min(by: { lhs, rhs in
                if lhs.start == rhs.start { return lhs.end < rhs.end }
                return lhs.start < rhs.start
            })
        else { return nil }

        let frameRate = PreviewAnimationCadence.framesPerSecond
        let frameDuration = 1 / Double(frameRate)
        let start = max(now, interval.start - 0.20)
        let end = min(
            duration,
            min(max(interval.end + 0.20, start + 0.50), start + 2.50)
        )
        let firstFrame = max(Int(floor(start / frameDuration)), 0)
        let lastFrame = max(Int(ceil(end / frameDuration)), firstFrame)
        return firstFrame...lastFrame
    }
}
