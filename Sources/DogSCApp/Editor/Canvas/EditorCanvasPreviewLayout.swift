import RecorderCore
import SwiftUI

extension CanvasPreview {
    func previewLayout(
        canvasSize: CGSize,
        playbackTime: TimeInterval,
        tracks: EditorCanvasPlaybackTracks
    ) -> CanvasPreviewLayout {
        let started = EditorUpdateDiagnostics.shared?.start()
        defer { EditorUpdateDiagnostics.shared?.record(.canvasLayout, since: started) }
        let sourceID = mediaSession.sourceID(at: playbackTime)
        let recordingGeometry = mediaSession.prepared?.recordingGeometry ?? [:]
        let geometry = sourceID.flatMap { recordingGeometry[$0] }
        let currentSize = geometry?.screenSize ?? mediaSession.primarySourceDisplaySize
        let sourceAspect = project.timeline.insertedMedia(atOutputTime: playbackTime)?.sourceAspectRatio
            ?? Double(currentSize.width / max(currentSize.height, 1))
        let primarySize = mediaSession.canvasSourceSize(for: project)
        let sourceCanvasDimensions = project.canvas.pixelDimensions(
            resolution: .source,
            sourceAspectRatio: Double(primarySize.width / max(primarySize.height, 1)),
            sourcePixelSize: CanvasDimensions(
                width: max(Int(primarySize.width.rounded()), 2),
                height: max(Int(primarySize.height.rounded()), 2)
            )
        )
        let previewRasterCanvasSize = CanvasPreviewRasterPolicy.pixelSize(
            points: canvasSize,
            displayScale: displayScale,
            mode: transientAspectRatio == nil ? previewResolutionMode : .low,
            fullResolution: CGSize(
                width: sourceCanvasDimensions.width,
                height: sourceCanvasDimensions.height
            )
        )
        let baseProject = overlayAuthoringProject(at: playbackTime, stickerTrack: tracks.stickers)
        let evaluatedProject = baseProject.sceneProject(atOutputTime: playbackTime)
        let stickerTrack = evaluatedProject.timeline.stickerClips == project.timeline.stickerClips
            ? tracks.stickers : StickerTransitionTrack(evaluatedProject.timeline.stickerClips)
        let mediaPlan = mediaSession.mediaPlan
        let transitions = aspectCache.transitions(for: project, primary: mediaPlan?.primary, geometry: recordingGeometry)
        let pointerEvaluation = mediaPlan?.pointer.evaluation(
            at: playbackTime,
            motion: evaluatedProject.motion,
            style: evaluatedProject.cursorStyle
        ) ?? PointerTrackEvaluation(position: nil, cursor: nil)
        let cursorMetrics = CursorAssetLibrary.resolvedAsset(
            for: evaluatedProject.cursorStyle.assetID
        )?.metrics
        let comparing = showsEditingControls && editorStore.comparesScreenEffects
        let frameScene = FrameSceneEvaluator.scene(
            project: baseProject,
            time: playbackTime,
            outputDuration: mediaSession.outputDuration,
            canvasSize: CompositionSize(
                width: Double(canvasSize.width),
                height: Double(canvasSize.height)
            ),
            sourceAspectRatio: Double(sourceAspect),
            cameraSourceSize: geometry?.cameraSize.map { CompositionSize(width: $0.width, height: $0.height) },
            pointerTrack: mediaPlan?.pointer,
            pointerEvaluation: pointerEvaluation,
            cursorMetrics: cursorMetrics,
            cursorMetricsByAssetID: CursorAssetLibrary.metricsByAssetID,
            zoomTrack: tracks.zoom,
            screenMotionTrack: tracks.screenMotion,
            cameraMotionTrack: tracks.cameraMotion,
            stickerTrack: stickerTrack,
            overlayIndex: tracks.overlays,
            cameraTimeline: mediaPlan?.camera,
            recordingSourceID: sourceID,
            recordingMatches: mediaPlan?.recordingMatches ?? [:],
            recordingAspects: transitions,
            layoutAspectRatio: previewAspectRatio,
            bypassScreenEffects: comparing
        )
        let makeEvaluation: (CGSize) -> CanvasPlaybackEvaluationContext = { rasterSize in
            CanvasPlaybackEvaluationContext(
                project: baseProject,
                outputDuration: mediaSession.outputDuration,
                frameRate: evaluatedProject.exportSettings.frameRate.rawValue,
                rasterCanvasSize: CompositionSize(
                    width: Double(rasterSize.width),
                    height: Double(rasterSize.height)
                ),
                sourceAspectRatio: Double(sourceAspect),
                cameraSourceSize: geometry?.cameraSize.map { CompositionSize(width: $0.width, height: $0.height) },
                cameraPlan: mediaPlan?.camera,
                pointerTrack: mediaPlan?.pointer,
                cursorMetrics: cursorMetrics,
                cursorMetricsByAssetID: CursorAssetLibrary.metricsByAssetID,
                zoomTrack: tracks.zoom,
                screenMotionTrack: tracks.screenMotion,
                cameraMotionTrack: tracks.cameraMotion,
                stickerTrack: stickerTrack,
                overlayIndex: tracks.overlays,
                primaryPlan: mediaPlan?.primary,
                recordingGeometry: recordingGeometry,
                aspectTransitions: transitions,
                recordingMatches: mediaPlan?.recordingMatches ?? [:],
                layoutAspectRatio: previewAspectRatio,
                bypassScreenEffects: comparing
            )
        }
        let previewEvaluation = makeEvaluation(previewRasterCanvasSize)
        let visibleFrame = previewEvaluation.frame(at: playbackTime)
        return CanvasPreviewLayout(
            frameScene: frameScene,
            rasterFrameScene: visibleFrame.semanticScene,
            renderPlan: visibleFrame.renderPlan,
            playbackEvaluation: previewEvaluation
        )
    }

    func overlayAuthoringProject(
        at playbackTime: TimeInterval,
        stickerTrack: StickerTransitionTrack
    ) -> RecorderProject {
        guard !playbackController.isPlaying else { return project }
        let frameDuration = 1 / Double(max(project.exportSettings.frameRate.rawValue, 1))
        var authored = project.settlingSegmentAppearance(atOutputTime: playbackTime)
        for index in stickerTrack.initialFrameIndices(at: playbackTime, frameDuration: frameDuration) {
            authored.timeline.stickerClips[index].enterDuration = 0
        }
        if case let .mosaic(id) = editorStore.selection,
           let index = project.timeline.mosaicClips.firstIndex(where: { $0.id == id }) {
            let clip = project.timeline.mosaicClips[index]
            if clip.timing.contains(playbackTime),
               playbackTime - clip.timing.startTime <= frameDuration + 0.000_1 {
                authored.timeline.mosaicClips[index].transitionInDuration = 0
            }
        }
        return authored
    }
}
