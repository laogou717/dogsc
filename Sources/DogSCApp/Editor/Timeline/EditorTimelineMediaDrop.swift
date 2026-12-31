import RecorderCore
import SwiftUI

/// Both the hover indicator and the edit use the same trimmed programme
/// interval. Overlapping sounds need separate rows to stay selectable.
enum AudioDropPlacement {
    struct UnavailableRange: LocalizedError {
        var errorDescription: String? { appLocalized("音频选段超出了文件时长，请重新选取。") }
    }

    /// The player and the decoder can disagree by a few samples at EOF.
    /// Keep the requested start, even for a very short tail. An obsolete
    /// selection must never silently turn into the entire file.
    static func sourceSpan(_ marks: ClosedRange<Double>?, duration: Double) throws -> ClosedRange<Double> {
        guard duration.isFinite, duration > 0 else { throw UnavailableRange() }
        guard let marks else { return 0...duration }
        let start = max(0, marks.lowerBound), end = min(duration, marks.upperBound)
        guard marks.lowerBound.isFinite, marks.upperBound.isFinite, start < end else { throw UnavailableRange() }
        return start...end
    }

    static func timing(at time: Double, length: Double?, duration: Double) -> OverlayTiming {
        let start = min(max(time, 0), max(0, duration - min(0.25, length ?? 0.25)))
        return OverlayTiming(startTime: start, duration: min(length ?? duration, duration - start))
    }

    static func newLane(after lanes: [Int], locks: [TimelineTrackLock]) -> Int {
        var next = (lanes.max() ?? -1) + 1
        while locks.contains(.audio(next)) { next += 1 }
        return next
    }

    static func lane(for timing: OverlayTiming, preferred: Int?, clips: [AudioClip],
                     locks: [TimelineTrackLock]) -> Int {
        let occupied = Set(clips.compactMap { clip -> Int? in
            clip.timing.startTime < timing.endTime && timing.startTime < clip.timing.endTime ? clip.lane : nil
        })
        func free(_ n: Int) -> Bool { !occupied.contains(n) && !locks.contains(.audio(n)) }
        if let preferred, free(preferred) { return preferred }
        let lanes = clips.map(\.lane)
        return lanes.filter(free).min() ?? newLane(after: lanes, locks: locks)
    }
}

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

    private func mediaDropTarget(at point: CGPoint, time: Double, duration: Double) -> MediaDropTarget? {
        if let item = recordingDropPreview.item, item.kind == .audio {
            let timing = AudioDropPlacement.timing(at: time, length: item.duration, duration: duration)
            let hovered = audioLanes.first { index in
                let row = TimelineLane.audio(index)
                let top = laneTop(row)
                return point.y >= top && point.y < top + laneHeight(row)
            }
            let index = AudioDropPlacement.lane(for: timing, preferred: hovered,
                clips: editorStore.project.timeline.audioClips, locks: editorStore.trackLocks.tracks)
            return .overlay(.audio(index))
        }
        // A movement describes the programme at a time, so it can also
        // land on a hidden/folded zoom lane or on the primary filmstrip.
        if recordingDropPreview.item?.isMovement == true { return .main }
        if point.y >= primaryLaneTop && point.y < primaryLaneTop + primaryTimelineHeight { return .main }
        if let template = recordingDropPreview.item?.template, template.primary && !template.singleDesign { return nil }
        for lane in upperLanes + lowerLanes where point.y >= laneTop(lane) && point.y < laneTop(lane) + laneHeight(lane) {
            switch lane {
            case let .layer(index), let .titles(index):
                return .overlay(laneSummary.destinationRow(layer: index, title: recordingDropPreview.item?.isTitle == true))
            case .audio where recordingDropPreview.item?.scene != nil || recordingDropPreview.item?.template != nil: return nil
            case .audio, .groupHeader(.layers), .moreLayers: return .overlay(lane)
            default: break
            }
        }
        return nil
    }

    func updateMediaDrop(at point: CGPoint, isRecording: Bool, width: CGFloat, duration: Double) -> Bool {
        let raw = mainTrackDropTime(atX: point.x, width: width, duration: duration)
        guard let target = mediaDropTarget(at: point, time: raw, duration: duration),
              (!isRecording && recordingDropPreview.item?.overlayOnly != true) || target.recordingLane != nil else {
            recordingDropPreview.location = nil
            timelineSnap.reset()
            return false
        }
        let lane: TimelineLane?
        switch target {
        case .main: lane = nil
        case let .overlay(row): lane = row
        }
        let time: Double
        if draggingSound {
            time = AudioDropPlacement.timing(at: raw, length: recordingDropPreview.item?.duration, duration: duration).startTime
        } else if let title = recordingDropPreview.item?.template, !title.primary || lane != nil {
            time = min(max(raw, 0), max(0, duration - title.duration))
        } else if let scene = recordingDropPreview.item?.scene, scene.isOverlay || lane != nil {
            time = scene.overlayTiming(at: raw, duration: duration).startTime
        } else if recordingDropPreview.item?.isSticker == true {
            time = min(max(raw, 0), max(0, duration - 0.25))
        } else if lane == nil, recordingDropPreview.item?.overlayOnly != true, recordingDropPreview.item?.isMovement != true {
            time = timelineMap.map { RecordingProjectImport.insertionTime(raw, map: $0) } ?? raw
        } else {
            time = raw
        }
        let location = EditorRecordingDropPreview.Location(time: time, width: width, duration: duration, lane: lane)
        if recordingDropPreview.location != location { recordingDropPreview.location = location }
        return true
    }

    /// The time axis scrolls horizontally inside a separate vertical scroll
    /// view shared with the labels. Reveal the real landing row in both.
    func revealLowerLane(_ lane: TimelineLane, preview: Bool) {
        guard lowerLanes.contains(lane),
              let scroll = timelineScrollView?.superview?.enclosingScrollView,
              let doc = scroll.documentView else { return }
        scroll.layoutSubtreeIfNeeded()
        let clip = scroll.contentView
        let bottom = max(0, doc.bounds.height - clip.bounds.height)
        let origin = doc.isFlipped ? clip.bounds.minY : bottom - clip.bounds.minY
        let top = laneTop(lane)
        let last = top + laneHeight(lane)
        let offset = min(bottom, max(0, min(top, max(origin, last - clip.bounds.height))))
        guard abs(offset - origin) > 0.5 else { return }
        if preview { recordingDropPreview.rememberVerticalPosition(of: scroll) }
        clip.scroll(to: .init(x: clip.bounds.minX, y: doc.isFlipped ? offset : bottom - offset))
        scroll.reflectScrolledClipView(clip)
    }

    func clearMediaDrop() {
        if timelineMediaDragActive { timelineSnap.reset() }
        mainTrackDropX = nil
        recordingDropPreview.end()
    }

    func prepareMediaDrop(at point: CGPoint, width: CGFloat, duration: TimeInterval, isRecording: Bool) -> (@MainActor ([EditorMediaDrag.Item]) -> Void)? {
        let time = mainTrackDropTime(atX: point.x, width: width, duration: duration)
        guard let target = mediaDropTarget(at: point, time: time, duration: duration),
              (!isRecording && recordingDropPreview.item?.overlayOnly != true) || target.recordingLane != nil else { return nil }
        if draggingSound { recordingDropPreview.commitVerticalPosition() }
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
            if case let .score(cue, range) = item {
                let lane: Int? = if case let .overlay(.audio(n)) = target { n } else { nil }
                do {
                    MediaAudition.shared.stop()
                    let clip = try editorStore.addScore(cue, at: time, duration: duration, sourceRange: range, lane: lane)
                    multiSelection = []
                    selectedPrimarySegmentIDs = []
                    EditorAssetMonitor.shared.returnToProgramme()
                    revealTimelineTracks([.audioClip(clip.id)])
                    playbackController.seek(to: clip.timing.startTime, pausing: true)
                } catch { onError(appErrorDescription(error)) }
                return
            }
            if case let .sticker(key) = item {
                guard let lane = target.recordingLane else { return }
                let layer: Int? = if case let .layer(index) = lane { index } else { nil }
                do {
                    let clip = try editorStore.addShelfSticker(key, at: time, duration: duration, layer: layer)
                    multiSelection = []
                    selectedPrimarySegmentIDs = []
                    EditorAssetMonitor.shared.returnToProgramme()
                    revealTransferredOverlay()
                    editorStore.trackReveal.send(.sticker(clip.id))
                    playbackController.seek(to: clip.timing.startTime, pausing: true)
                } catch { onError(appErrorDescription(error)) }
                return
            }
            if case let .titleTemplate(id, digest) = item {
                guard let lane = target.recordingLane else { return }
                let layer: Int? = if case let .layer(index) = lane { index } else { nil }
                playbackController.pause(revealingPlayhead: false)
                Task { @MainActor in
                    do {
                        let placed = try await editorStore.placeSavedTitle(id, digest: digest, at: time,
                            onMain: lane == .mainTrack ? nil : false, layer: layer,
                            sourceDurations: sourceDurations, session: mediaSession)
                        multiSelection = placed.items.count > 1 ? placed.items : []
                        selectedPrimarySegmentIDs = placed.primaryIDs
                        EditorAssetMonitor.shared.returnToProgramme()
                        revealTimelineTracks(Array(placed.items))
                        editorStore.trackReveal.send(placed.selection)
                        playbackController.seek(to: placed.previewTime, pausing: true)
                        editorStore.claimTimelineKeyboardFocus()
                    } catch is CancellationError {}
                    catch { onError(appErrorDescription(error)) }
                }
                return
            }
            if case let .titleScene(scene) = item {
                guard let lane = target.recordingLane else { return }
                let layer: Int? = if case let .layer(index) = lane { index } else { nil }
                let main = lane == .mainTrack && !scene.isOverlay
                playbackController.pause(revealingPlayhead: false)
                Task { @MainActor in
                    do {
                        let placed = try await editorStore.addTitleScene(scene, at: time, onMain: main,
                            layer: layer, sourceDurations: sourceDurations, session: mediaSession)
                        multiSelection = []
                        selectedPrimarySegmentIDs = []
                        EditorAssetMonitor.shared.returnToProgramme()
                        revealTimelineTracks([placed.selection])
                        editorStore.trackReveal.send(placed.selection)
                        playbackController.seek(to: placed.previewTime, pausing: true)
                        editorStore.claimTimelineKeyboardFocus()
                    } catch is CancellationError { }
                    catch { onError(appErrorDescription(error)) }
                }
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
            if case let .recording(id, selection) = item {
                guard let lane = target.recordingLane else { return }
                let range = selection ?? editorStore.project.source(id)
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
            if asset.kind == .audio { MediaAudition.shared.stop() }
            let range = item.sourceRange ?? EditorAssetMonitor.shared.sourceRange(forPath: ProjectFiles.resolve(asset.path))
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
