import RecorderCore
import SwiftUI

extension EditorTimelineView {
    enum MediaDropTarget {
        case main
        case overlay(TimelineLane)

        var recordingLane: EditorDropLane? {
            switch self {
            case .main: .mainTrack
            case let .overlay(.layer(n)), let .overlay(.titles(n)): .layer(n)
            case .overlay(.groupHeader(.layers)), .overlay(.moreLayers): .newLayer
            default: nil
            }
        }
    }

    private func mediaDropTarget(at point: CGPoint) -> MediaDropTarget? {
        // A movement describes the programme at a time, so it can also
        // land on a hidden/folded zoom lane or on the primary filmstrip.
        if recordingDropPreview.item?.isMovement == true { return .main }
        if point.y >= primaryLaneTop && point.y < primaryLaneTop + primaryTimelineHeight { return .main }
        for lane in upperLanes + lowerLanes where point.y >= laneTop(lane) && point.y < laneTop(lane) + laneHeight(lane) {
            switch lane {
            case let .layer(index), let .titles(index):
                return .overlay(laneSummary.destinationRow(layer: index, title: recordingDropPreview.item?.isTitle == true))
            case .audio, .groupHeader(.layers), .moreLayers: return .overlay(lane)
            default: break
            }
        }
        return nil
    }

    func updateMediaDrop(at point: CGPoint, isRecording: Bool, width: CGFloat, duration: Double) -> Bool {
        if !timelineMediaDragActive { timelineMediaDragActive = true }
        guard let target = mediaDropTarget(at: point),
              (!isRecording && recordingDropPreview.item?.isTitle != true) || target.recordingLane != nil else {
            mediaDropLane = nil
            recordingDropPreview.location = nil
            timelineSnap.reset()
            return false
        }
        let lane: TimelineLane?
        switch target {
        case .main: lane = nil
        case let .overlay(row): lane = row
        }
        if mediaDropLane != lane { mediaDropLane = lane }
        let raw = mainTrackDropTime(atX: point.x, width: width, duration: duration)
        let time = lane == nil && recordingDropPreview.item?.kind != .audio
            && recordingDropPreview.item?.isTitle != true && recordingDropPreview.item?.isMovement != true
            ? timelineMap.map { RecordingProjectImport.insertionTime(raw, map: $0) } ?? raw : raw
        let location = EditorRecordingDropPreview.Location(time: time, width: width, duration: duration, lane: lane)
        if recordingDropPreview.location != location { recordingDropPreview.location = location }
        return true
    }

    func clearMediaDrop() {
        if timelineMediaDragActive { timelineSnap.reset() }
        timelineMediaDragActive = false
        mainTrackDropX = nil
        mediaDropLane = nil
        recordingDropPreview.end()
    }

    func prepareMediaDrop(at point: CGPoint, width: CGFloat, duration: TimeInterval, isRecording: Bool) -> (@MainActor ([EditorMediaDrag.Item]) -> Void)? {
        guard let target = mediaDropTarget(at: point),
              (!isRecording && recordingDropPreview.item?.isTitle != true) || target.recordingLane != nil else { return nil }
        let time = mainTrackDropTime(atX: point.x, width: width, duration: duration)
        return { items in
            let drop = TimelineMediaDrop(items)
            if !drop.projects.isEmpty { editorStore.requestRecordingImports(drop.projects, nil) }
            if drop.motions.count > 1 {
                let lane = target.recordingLane ?? .newLayer
                playbackController.pause(revealingPlayhead: false)
                Task { @MainActor in
                    do {
                        let start = try await editorStore.placeHTMLDrop(drop, at: time, lane: lane,
                            outputDuration: duration, sourceDurations: sourceDurations)
                        multiSelection = []
                        selectedPrimarySegmentIDs = []
                        if lane != .mainTrack {
                            revealTransferredOverlay()
                            playbackController.seek(to: start, pausing: true)
                        }
                        EditorAssetMonitor.shared.returnToProgramme()
                    } catch is CancellationError { }
                    catch { reportVisualTransferError(error) }
                }
                return
            }
            guard let item = drop.firstMedia else { return }
            if case let .movement(pace) = item {
                do {
                    let id = try editorStore.placeMovement(pace, at: time, in: mediaSession, duration: duration)
                    multiSelection = []
                    selectedPrimarySegmentIDs = []
                    EditorAssetMonitor.shared.returnToProgramme()
                    revealTimelineTracks([.zoom(id)])
                    playbackController.seek(to: time, pausing: true)
                    editorStore.selection = .zoom(id)
                } catch { onError(appErrorDescription(error)) }
                return
            }
            if case let .score(cue) = item {
                let lane: Int? = if case let .overlay(.audio(n)) = target { n } else { nil }
                do {
                    MediaAudition.shared.stop()
                    let clip = try editorStore.addScore(cue, at: time, duration: duration, lane: lane)
                    multiSelection = []
                    selectedPrimarySegmentIDs = []
                    EditorAssetMonitor.shared.returnToProgramme()
                    revealTimelineTracks([.audioClip(clip.id)])
                    playbackController.seek(to: clip.timing.startTime, pausing: true)
                } catch { onError(appErrorDescription(error)) }
                return
            }
            if case let .title(card) = item {
                guard let lane = target.recordingLane else { return }
                let layer: Int? = if case let .layer(index) = lane { index } else { nil }
                do {
                    let clip = try editorStore.addTitle(card, at: time, duration: duration, layer: layer)
                    multiSelection = []
                    selectedPrimarySegmentIDs = []
                    EditorAssetMonitor.shared.returnToProgramme()
                    revealTransferredOverlay()
                    playbackController.seek(to: clip.titlePreviewTime, pausing: true)
                } catch { onError(appErrorDescription(error)) }
                return
            }
            // A file dragged out of the monitor brings its in and out marks:
            // the drop lands the marked span at the point it was dropped on.
            if case let .recording(id) = item {
                guard let lane = target.recordingLane else { return }
                let range = editorStore.project.source(id)
                    .flatMap { RecordingSourcePresentation.url($0) }
                    .flatMap { EditorAssetMonitor.shared.sourceRange(forPath: $0.path) }
                if lane == .mainTrack {
                    editorStore.insertRecording(id, at: time, sourceRange: range)
                } else {
                    playbackController.seek(to: time, pausing: true)
                    Task { @MainActor in
                        do {
                            try await editorStore.addRecordingOverlay(id, at: time, outputDuration: duration,
                                lane: lane, sourceRange: range)
                            EditorAssetMonitor.shared.returnToProgramme()
                            revealTransferredOverlay()
                        } catch { onError(appErrorDescription(error)) }
                    }
                }
                return
            }
            guard let asset = EditorMediaDrag.asset(for: item, in: editorStore) else {
                onError(appLocalized("无法读取拖入的素材，请重新拖入。"))
                return
            }
            let range = EditorAssetMonitor.shared.sourceRange(forPath: ProjectFiles.resolve(asset.path))
            switch target {
            case .main:
                editorStore.placeMediaAssetAt(asset.id, time, lane: .mainTrack, sourceRange: range)
            case let .overlay(lane):
                let destination: EditorDropLane
                switch lane {
                case let .audio(n) where asset.kind == .audio: destination = .audio(n)
                case let .layer(n) where asset.kind != .audio, let .titles(n) where asset.kind != .audio: destination = .layer(n)
                default: destination = asset.kind == .audio ? .newAudio : .newLayer
                }
                editorStore.placeMediaAssetAt(asset.id, time, lane: destination, sourceRange: range)
            }
        }
    }
}

/// Finder's provider order is the edit order, including files already in the bin.
struct TimelineMediaDrop {
    var projects: [URL] = []
    var motions: [URL] = []
    var otherFiles: [URL] = []
    var firstMedia: EditorMediaDrag.Item?

    init(_ items: [EditorMediaDrag.Item]) {
        for item in items {
            if case let .file(url) = item {
                if url.pathExtension.lowercased() == "dogscproject" {
                    projects.append(url)
                    continue
                }
                if HTMLMotion.isHTMLMotion(url.path) { motions.append(url) }
                else { otherFiles.append(url) }
            }
            if firstMedia == nil { firstMedia = item }
        }
    }
}

extension EditorStore {
    /// Commit the bin and the complete cut once. Never hold an undo group open
    /// while generating main-track clock movies.
    func placeHTMLDrop(_ drop: TimelineMediaDrop, at time: TimeInterval, lane: EditorDropLane,
                       outputDuration: TimeInterval, sourceDurations: [UUID: TimeInterval]) async throws -> TimeInterval {
        let original = project.timeline
        var timeline = original
        let assets = stageMediaAssets(drop.motions, in: &timeline)
        guard !assets.isEmpty, assets.count == drop.motions.count,
              assets.allSatisfy({ $0.kind == .animation }) else {
            throw CocoaError(.fileReadUnknown)
        }
        if !drop.otherFiles.isEmpty { _ = stageMediaAssets(drop.otherFiles, in: &timeline) }
        let entries = try assets.map { asset in
            let url = ProjectFiles.url(asset.path)
            let range = EditorAssetMonitor.shared.sourceRange(forPath: url.path)
            let html = try String(contentsOf: url, encoding: .utf8)
            let declared = HTMLMotion.declaredDuration(in: html) ?? 3
            let length = range.map { max($0.upperBound - $0.lowerBound, lane == .mainTrack ? 0.1 : 0.05) }
                ?? (lane == .mainTrack ? max(declared, 0.2) : declared)
            return (asset: asset, start: range?.lowerBound ?? 0, duration: length, declared: declared)
        }
        if lane == .mainTrack {
            let generation = recordingImportGeneration
            var segments: [RecordingSegment] = []
            var standIns: [URL] = []
            defer { for url in standIns { try? FileManager.default.removeItem(at: url) } }
            for entry in entries {
                let (media, url) = try await prepareHTMLMedia(path: entry.asset.path, name: entry.asset.name,
                    duration: entry.duration, usesFrameStyle: false, sound: nil, sourceStart: entry.start,
                    fileDuration: entry.declared)
                standIns.append(url)
                guard generation == recordingImportGeneration, project.timeline == original else {
                    throw RecordingImportError.changed
                }
                segments.append(RecordingSegment(sourceStart: entry.start, sourceDuration: entry.duration, media: media))
            }
            let result = try ProjectTimelineEditing.insertPrimarySegments(in: timeline, segments: segments,
                atOutputTime: time, sourceDurations: sourceDurations, splitEffectsAtInsertion: false)
            try replaceTimeline(with: result, actionName: "放置素材")
            standIns.removeAll()
            selection = .primarySegment(segments[0].id)
            claimTimelineKeyboardFocus()
            return time
        }

        let span = entries.reduce(0) { $0 + $1.duration }
        guard span.isFinite, span <= outputDuration + 1e-6 else { throw VisualTrackTransferError.insufficientMainDuration }
        let start = min(max(0, time), max(0, outputDuration - span))
        let layer: Int
        if case let .layer(n) = lane { layer = n }
        else { layer = timeline.visualLayer(for: OverlayTiming(startTime: start, duration: span)) }
        var cursor = start
        let clips = try entries.map { entry in
            let timing = OverlayTiming(startTime: cursor, duration: entry.duration)
            cursor = timing.endTime
            return try Self.makeAnimationClip(path: entry.asset.path, timing: timing, layer: layer, sourceStart: entry.start)
        }
        timeline.animationClips.append(contentsOf: clips)
        try replaceTimeline(with: timeline, actionName: "放置素材")
        selection = .animation(clips[0].id)
        claimTimelineKeyboardFocus()
        return start
    }
}
