import AppKit
import Foundation
import RecorderCore
import SwiftUI

extension EditorView {

    func performEditorCommand(_ operation: () throws -> Void) {
        do {
            try operation()
        } catch {
            hostActions.reportError(error.localizedDescription)
        }
    }

    var editorWindow: NSWindow? {
        NSApp.windows.first { $0.identifier?.rawValue == "cn.laogou.dogsc.editor-window" }
    }

    func beginCrop(sourceID requestedSourceID: UUID? = nil) {
        guard cropPresentation.permits(.beginCrop) else { return }
        playbackController.endHoverPreview()
        playbackController.pause()
        guard let map = try? TimelineMap(sourceSequence: editorStore.project.timeline.sourceSequence,
            sourceDurations: mediaSession.sourceDurations) else { return }
        let now = playbackController.latestOutputTime
        let time = EditorPlaybackClockPolicy.frameLookupTime(now, duration: map.outputDuration)
        let current = map.segment(atOutputTime: time)
        let inserted = requestedSourceID == nil && current?.media?.imagePath == nil && current?.media?.motionPath == nil
            ? current.flatMap { $0.media == nil ? nil : $0 } : nil
        let candidates = map.segments.filter { $0.media == nil && (requestedSourceID == nil || $0.sourceID == requestedSourceID) }
        guard let target = inserted ?? candidates.first(where: { $0.id == current?.id }) ?? candidates.min(by: {
            min(abs($0.outputStart - now), abs($0.outputEnd - now)) < min(abs($1.outputStart - now), abs($1.outputEnd - now))
        }) else { return }
        if target.id != current?.id {
            playbackController.seek(to: target.outputStart + min(0.05, target.outputDuration / 2), loadsPausedFrame: false)
        }
        func enterCrop() {
            EditorAssetMonitor.shared.returnToProgramme()
            cropSourceID = target.media == nil ? target.sourceID : nil
            EditorCropAspectLock.shared.beginSession()
            EditorCropScope.shared.begin(
                segmentID: target.id,
                occurrences: target.media == nil ? editorStore.project.segmentCount(forSourceID: target.sourceID) : 1,
                isSegmentOnly: target.media != nil || editorStore.project.timeline.recordingSegment(id: target.id)?.crop != nil
            )
            editorStore.beginInteraction(tool: .crop, selection: .crop, commandScope: .project)
        }

        if playbackController.cropStill(for: target.id) != nil {
            enterCrop()
            return
        }
        // Pausing playback or choosing a different recording can require a decode.
        // Keep the programme visible until that frame can appear with its handles.
        let seek = playbackController.seekToken
        let generation = editorStore.recordingImportGeneration
        let selection = editorStore.selection
        let project = editorStore.project
        playbackController.refreshPausedFrames(at: playbackController.latestOutputTime)
        let decode = playbackController.pausedFrameTask
        Task { @MainActor in
            await decode?.value
            guard !Task.isCancelled, decode?.isCancelled != true,
                  playbackController.seekToken == seek, !playbackController.isPlaying,
                  editorStore.recordingImportGeneration == generation, editorStore.project == project,
                  editorStore.selection == selection, cropPresentation.permits(.beginCrop) else { return }
            enterCrop()
        }
    }

    func confirmCrop() {
        guard cropPresentation.permits(.confirmCrop) else { return }
        WindowAppearanceTransition.crossfade(editorWindow, waitsForPreviewFrame: true) {
            do {
                _ = try editorStore.commitInteraction(
                    actionName: EditorCropScope.shared.isSegmentOnly ? "裁切此片段" : "裁切屏幕")
            } catch {
                editorStore.cancelInteraction()
                hostActions.reportError(error.localizedDescription)
            }
            editorStore.selection = .screen
        }
    }

    func discardCrop() {
        guard cropPresentation.permits(.cancelCrop) else { return }
        WindowAppearanceTransition.crossfade(editorWindow, waitsForPreviewFrame: true) {
            editorStore.cancelInteraction()
            editorStore.selection = .screen
        }
    }

    func resetCrop() {
        guard cropPresentation.permits(.resetCrop) else { return }
        EditorCropAspectLock.shared.aspect = .free
        withAnimation(SpringMotion.standard) {
            cropDraftBinding.wrappedValue = .full
        }
    }


    var cropDraftBinding: Binding<NormalizedCrop> {
        Binding(
            get: { EditorCropScope.shared.crop(in: editorStore, sourceID: cropSourceID) },
            set: { crop in
                guard cropPresentation.isActive else { return }
                EditorCropScope.shared.update(crop, in: editorStore, sourceID: cropSourceID)
            }
        )
    }

    func resolveExternalAction(_ action: EditorExternalAction) {
        let wasCropping = isCropping
        _ = editorStore.prepareForExternalAction(action)
        guard wasCropping else { return }
        if editorStore.selection == .crop {
            editorStore.selection = .screen
        }
    }

}
