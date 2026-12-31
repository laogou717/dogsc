import AppKit
import RecorderCore

struct TitleScenePlacement {
    let selection: EditorSelection
    let previewTime: TimeInterval
}

extension TitleScene {
    /// Preserve the full entrance when placing at the end of a project.
    /// The drop ghost uses the same start time as the committed edit.
    func overlayTiming(at time: TimeInterval, duration: TimeInterval) -> OverlayTiming {
        let length = min(duration, definition.duration)
        return OverlayTiming(startTime: min(max(time, 0), max(duration - length, 0)), duration: length)
    }
}

extension EditorStore {
    /// A full-screen interlude splits the programme once at the cut. A callout
    /// stays above the source picture, without interrupting the narration.
    @discardableResult
    func addTitleScene(_ scene: TitleScene, at time: TimeInterval, onMain: Bool,
                       layer: Int? = nil, sourceDurations: [UUID: TimeInterval],
                       session: EditorMediaSession? = nil) async throws -> TitleScenePlacement {
        guard let package = ProjectFiles.package else { throw CocoaError(.fileNoSuchFile) }
        let original = project.timeline.sourceSequence
        let map = try TimelineMap(sourceSequence: original, sourceDurations: sourceDurations)
        let spec = scene.definition
        let overlay = scene.overlayTiming(at: time, duration: map.outputDuration)
        let start = onMain ? RecordingProjectImport.insertionTime(time, map: map) : overlay.startTime
        let id = UUID()
        let needsPhoto = scene.background(overlay: !onMain) == .cutPhoto
        let still = needsPhoto ? await session?.thumbnail(
            atOutputTime: min(start, max(0, map.outputDuration - 1 / 30)),
            maximumSize: CGSize(width: 1920, height: 1080)) : nil
        func checkTarget() throws {
            try Task.checkCancellation()
            guard ProjectFiles.package == package, interaction == nil, !cropPresentation.isActive,
                  original == project.timeline.sourceSequence else { throw RecordingImportError.changed }
        }
        try checkTarget()
        // Encoding a full-resolution cut frame and reading the sound should
        // not block timeline gestures. Publish only after rechecking the edit.
        let assets = try await Task.detached(priority: .userInitiated) {
            try TitleSceneAssets(scene: scene, still: still, overlay: !onMain)
        }.value
        try checkTarget()

        var standIn: URL?
        defer { if let standIn { try? FileManager.default.removeItem(at: standIn) } }
        let selection: EditorSelection
        let previewTime: Double
        var timeline: ProjectTimeline
        if onMain {
            let file = try await StillVideoMaker.makeSolid(color: CGColor(gray: 0, alpha: 1),
                into: package.appendingPathComponent("Inserted", isDirectory: true), duration: spec.duration + 0.1)
            standIn = file
            try checkTarget()
            var media = InsertedMedia(path: ProjectFiles.portable(file.path), fileDuration: spec.duration,
                name: appLocalized(spec.name), usesFrameStyle: false, motionPath: assets.pagePath, soundPath: assets.soundPath)
            media.titleSceneID = scene.rawValue
            media.transferSound = VisualClipSound(path: assets.soundPath)
            let segment = RecordingSegment(id: id, sourceStart: 0, sourceDuration: spec.duration, media: media)
            timeline = try ProjectTimelineEditing.insertPrimarySegments(in: project.timeline, segments: [segment],
                audioOverrides: scene == .blackout ? [id: PrimarySegmentAudioOverrides(isSystemMuted: true)] : [:],
                atOutputTime: start, sourceDurations: sourceDurations, splitEffectsAtInsertion: true,
                snapsToBoundaries: false)
            selection = .primarySegment(id)
            previewTime = start + spec.poster
        } else {
            timeline = project.timeline
            let index = timeline.visualLayer(for: overlay, preferring: layer)
            var clip = AnimationClip(id: id, timing: overlay, sourcePath: assets.pagePath, width: 1, layerIndex: index)
            clip.titleSceneID = scene.rawValue
            clip.soundtrack = VisualClipSound(path: assets.soundPath)
            if scene == .blackout { clip.soundtrack?.isMuted = true }
            timeline.animationClips.append(clip)
            selection = .animation(id)
            previewTime = start + min(spec.poster, overlay.duration * 0.85)
        }

        guard let command = ProjectCommand.replacingTimeline(in: project, with: timeline)
        else { throw RecordingImportError.changed }
        try apply(command, actionName: appLocalized("添加动态标题"), registersUndo: true) {
            try assets.publish(in: package)
        }
        standIn = nil
        self.selection = selection
        return TitleScenePlacement(selection: selection, previewTime: previewTime)
    }
}

extension EditorView {
    func placeTitleScene(_ scene: TitleScene, onMain: Bool) {
        let time = playbackController.outputTime
        let durations = mediaSession.sourceDurations
        playbackController.pause(revealingPlayhead: false)
        EditorAssetMonitor.shared.returnToProgramme()
        Task { @MainActor in
            do {
                let placed = try await editorStore.addTitleScene(scene, at: time, onMain: onMain,
                    sourceDurations: durations, session: mediaSession)
                performShelfCommand(.inspect(placed.selection, at: placed.previewTime))
            } catch is CancellationError { }
            catch { hostActions.reportError(appErrorDescription(error)) }
        }
    }
}
