import AppKit
import AVFoundation
import CoreImage
import DogSCAgentProtocol
import Foundation
import Network
import os
import RecorderCore

extension AgentBridgeServer {
    func timelineDescription() throws -> [String: Any] {
        let store = try editingStore()
        let t = store.project.timeline
        let motionNames = HTMLMotionEditing.DisplayNames(assets: t.mediaAssets)
        var main: [[String: Any]] = []
        let map = try? TimelineMap(sourceSequence: t.sourceSequence, sourceDurations: recordingDurations())
        if let map {
            for s in map.segments {
                var row: [String: Any] = ["id": s.id.uuidString, "start": s.outputStart, "end": s.outputStart + s.outputDuration]
                if !s.isInserted {
                    row["source"] = ["id": s.sourceID.uuidString, "name": store.project.source(s.sourceID)?.name ?? "",
                                     "start": s.sourceStart, "end": s.sourceEnd]
                }
                if s.playbackRate != 1 { row["speed"] = s.playbackRate }
                if let media = s.media { row["inserted"] = media.name; if media.motionPath != nil { row["kind"] = "htmlMotion" } }
                main.append(row)
            }
        }
        func span(_ start: Double, _ end: Double) -> [String: Any] { ["start": start, "end": end] }
        let videos: [[String: Any]] = t.videoClips.map { clip in
            ["id": clip.id.uuidString, "kind": "video", "name": URL(fileURLWithPath: clip.sourcePath).lastPathComponent,
             "start": clip.timing.startTime, "end": clip.timing.endTime, "layerIndex": clip.layerIndex,
             "selected": store.selection == .videoClip(clip.id), "maskShape": clip.maskShape.rawValue,
             "maskCornerRadius": clip.maskCornerRadius, "cameraMode": clip.cameraMode.rawValue]
        }
        let orderedZooms = t.zoomClips.sorted { $0.startTime < $1.startTime }
        let duration = outputDuration()
        let zoomJoins = ZoomTarget.allCases.flatMap { target -> [[String: Any]] in
            let evaluatedZooms = ZoomTransitionResolution.resolve(orderedZooms.filter { $0.target == target }, outputDuration: duration)
            return evaluatedZooms.indices.dropFirst().map { i -> [String: Any] in
                let left = evaluatedZooms[i - 1], right = evaluatedZooms[i]
                let gap = right.startTime - left.endTime
                let continuous = abs(gap) <= ZoomInterpolator.adjacencyTolerance
                let rightEnter = continuous && right.enterDuration <= 0.001
                    ? min(store.project.motion.defaultZoomTransitionDuration, right.duration) : right.enterDuration
                return ["leftId": left.id.uuidString, "rightId": right.id.uuidString,
                    "target": target.rawValue, "gap": gap, "continuous": continuous,
                    "leftExitDuration": left.exitDuration, "rightEnterDuration": rightEnter,
                    "fullFrameHold": continuous ? 0 : max(0, right.startTime - left.endTime - left.exitDuration)]
            }
        }
        return [
            "outputDuration": outputDuration(),
            "revision": try AgentTimelineAccess.revision(store.project),
            "mainTrack": main,
            "markers": AgentTimelineAccess.markerRows(store.project, map: map),
            "zooms": t.zoomClips.map { span($0.startTime, $0.endTime).merging(
                ["id": $0.id.uuidString, "target": $0.target.rawValue, "scale": $0.scale, "x": $0.focus.x, "y": $0.focus.y,
                 "enterDuration": $0.enterDuration,
                 "exitDuration": $0.requestedExitDuration(defaultTransition: store.project.motion.defaultZoomTransitionDuration),
                 "easing": $0.easing.rawValue,
                 "automatic": $0.origin == .automatic]) { a, _ in a } },
            "zoomJoins": zoomJoins,
            "zoomTiming": "start begins the entrance; end finishes the hold and starts the return. zoomJoins reports evaluated transitions and time held at 1x before the next entrance. Touching zooms on the same target continue directly from its preceding state. Timing/continuity choices are editable, not automatic merge decisions.",
            "motion3d": t.screenMotionClips.map { span($0.timing.startTime, $0.timing.endTime).merging(
                ["id": $0.id.uuidString, "rotationX": $0.target.rotationX, "rotationY": $0.target.rotationY,
                 "rotationZ": $0.target.rotationZ, "scale": $0.target.scale]) { a, _ in a } },
            "highlights": t.mosaicClips.map { span($0.timing.startTime, $0.timing.endTime).merging(
                ["id": $0.id.uuidString, "style": $0.style.rawValue,
                 "box": ["x": $0.sourceRect.x, "y": $0.sourceRect.y, "width": $0.sourceRect.width, "height": $0.sourceRect.height]]) { a, _ in a } },
            "overlays": t.animationClips.map { span($0.timing.startTime, $0.timing.endTime).merging(
                ["id": $0.id.uuidString, "kind": "motion", "layerIndex": $0.layerIndex, "name": motionNames.name(for: $0.sourcePath)]) { a, _ in a } }
                + t.stickerClips.map { span($0.timing.startTime, $0.timing.endTime).merging(["id": $0.id.uuidString, "kind": "image", "layerIndex": $0.layerIndex]) { a, _ in a } }
                + videos,
            "audio": t.audioClips.map { span($0.timing.startTime, $0.timing.endTime).merging(
                ["id": $0.id.uuidString, "kind": $0.kind.rawValue,
                 "name": URL(fileURLWithPath: $0.sourcePath).deletingPathExtension().lastPathComponent]) { a, _ in a } },
            "subtitles": t.subtitleCues.count,
        ]
    }

    static func normalizedCuts(_ raw: [[String: Any]], duration: Double) throws -> [(Double, Double)] {
        var requested: [(Double, Double)] = []
        for r in raw {
            guard let start = r["start"] as? NSNumber, let end = r["end"] as? NSNumber,
                  CFGetTypeID(start) != CFBooleanGetTypeID(), CFGetTypeID(end) != CFBooleanGetTypeID() else {
                throw BridgeError(message: "Cut endpoints must be numbers in seconds.")
            }
            let a = start.doubleValue, b = end.doubleValue
            guard a.isFinite, b.isFinite, a >= 0, b <= duration + 0.000_01, b - a > 1.0 / 120_000 else {
                throw BridgeError(message: "Every cut must be a finite range within the current program, longer than the timeline precision (1/120000 s); nothing was changed.")
            }
            requested.append((a, min(b, duration)))
        }
        requested.sort { $0.0 < $1.0 }
        var ranges: [(Double, Double)] = []
        for range in requested {
            if let last = ranges.last, range.0 - last.1 <= 1.0 / 120_000 {
                ranges[ranges.count - 1].1 = max(last.1, range.1)
            } else { ranges.append(range) }
        }
        guard !ranges.isEmpty else { throw BridgeError(message: "ranges [{start,end}] (output seconds) are required.") }
        return ranges
    }

    nonisolated static func applyingCuts(_ validatedRanges: [(Double, Double)], to original: RecorderProject,
                                         sourceDurations full: [UUID: TimeInterval],
                                         progress: ((Int) -> Void)? = nil) throws
        -> (timeline: ProjectTimeline, removed: Int, seconds: Double, duration: Double, applied: [(Double, Double)]) {
        var timeline = original.timeline
        var removed = 0, removedSeconds = 0.0
        var appliedRanges: [(Double, Double)] = []
        let transition = original.motion.defaultZoomTransitionDuration
        for (index, range) in validatedRanges.enumerated() {
            let (start, end) = range
            try Task.checkCancellation()
            for edge in [end, start] {
                let currentMap = try TimelineMap(sourceSequence: timeline.sourceSequence, sourceDurations: full)
                if currentMap.segments.contains(where: { edge > $0.outputStart + 1.0 / 120_000 && edge < $0.outputEnd - 1.0 / 120_000 }) {
                    timeline = try ProjectTimelineEditing.splitPrimarySegment(
                        in: timeline, atOutputTime: edge, newRightSegmentID: UUID(), sourceDurations: full)
                }
            }
            let after = try TimelineMap(sourceSequence: timeline.sourceSequence, sourceDurations: full)
            let inside = after.segments.filter {
                $0.outputStart >= start - 1.0 / 120_000 && $0.outputEnd <= end + 1.0 / 120_000
            }
            if let first = inside.first, let last = inside.last {
                appliedRanges.append((first.outputStart, last.outputEnd))
            }
            for segment in inside.reversed() {
                try Task.checkCancellation()
                timeline = try ProjectTimelineEditing.removePrimarySegment(
                    from: timeline, segmentID: segment.id, sourceDurations: full, defaultTransitionDuration: transition)
            }
            if !inside.isEmpty { removed += 1; removedSeconds += inside.reduce(0) { $0 + $1.outputDuration } }
            progress?(index + 1)
        }
        let duration = try TimelineMap(sourceSequence: timeline.sourceSequence, sourceDurations: full).outputDuration
        return (timeline, removed, removedSeconds, duration, appliedRanges)
    }

    func cutRanges(_ raw: [[String: Any]], revision: Any? = nil, analyzedContext: SpeechContext? = nil,
                           retries: Int = 2) async throws -> [String: Any] {
        let store = try editingStore()
        guard store.interaction == nil else { throw AgentCutRevisions.Conflict.busy }
        let full = recordingDurations()
        guard !full.isEmpty else { throw BridgeError(message: "The project media is not ready yet.") }
        let originalMap = try TimelineMap(sourceSequence: store.project.timeline.sourceSequence, sourceDurations: full)
        var ranges = try Self.normalizedCuts(raw, duration: originalMap.outputDuration)
        let first = ranges[0].0
        try cutRevisions.validate(revision, project: store.project, durations: full, rippleFrom: first)
        ranges.reverse()
        let original = store.project
        let reviewSnapshot = speechAnalysis.flatMap { cached in
            (try? speechContext(store: store, language: cached.context.language, mode: cached.context.mode)) == cached.context ? cached : nil
        }
        let validatedRanges = ranges
        timelineActivity.resolve(validatedRanges.map { .init(start: $0.0, end: $0.1) })
        if AgentOperationLog.shared != nil {
            recordDiagnostics("timeline.cut.resolved", turn: currentTurn, fields: [
                "analysisId": reviewSnapshot?.analysis.id as Any? ?? NSNull(),
                "analysisSnapshotMatched": reviewSnapshot != nil,
                "resolvedRanges": ranges.map { ["start": $0.0, "end": $0.1] },
            ])
        }
        let turn = currentTurn
        let call = turn == nil || retries < 2 ? nil : AgentOperationLog.callID
        let (receipts, writer) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(9))
        let worker = Task.detached(priority: .userInitiated) {
            defer { writer.finish() }
            let total = validatedRanges.count
            var next = ContinuousClock.now
            let group = max(1, (total + 7) / 8)
            return try Self.applyingCuts(validatedRanges, to: original, sourceDurations: full) { count in
                guard call != nil else { return }
                if count == total || count.isMultiple(of: group) || ContinuousClock.now >= next {
                    writer.yield(count)
                    next = ContinuousClock.now.advanced(by: .milliseconds(70))
                }
            }
        }
        let (timeline, removed, removedSeconds, duration, appliedRanges) = try await withTaskCancellationHandler {
            if let call {
                try await timelineActivity.streamCuts(receipts, call: call, total: validatedRanges.count, progress: liveProgress)
            }
            return try await worker.value
        } onCancel: { worker.cancel() }
        try Task.checkCancellation()
        guard currentTurn == turn else { throw CancellationError() }
        guard self.store === store, recordingDurations() == full else { throw AgentCutRevisions.Conflict.clock }
        guard store.interaction == nil else { throw AgentCutRevisions.Conflict.busy }
        if let context = analyzedContext, try speechContext(store: store, language: context.language, mode: context.mode) != context {
            throw AgentCutRevisions.Conflict.clock
        }
        if store.project != original {
            try AgentCutRevisions.validateChanges(from: original, to: store.project, rippleFrom: first)
            guard retries > 0 else { throw AgentCutRevisions.Conflict.busy }
            return try await cutRanges(raw, revision: revision, analyzedContext: analyzedContext, retries: retries - 1)
        }
        var cutReview: [String: Any] = ["available": false, "reason": "No matching speech analysis for the pre-cut audio."]
        if let cached = reviewSnapshot,
           (try? speechContext(store: store, language: cached.context.language, mode: cached.context.mode)) == cached.context {
            cutReview = cached.analysis.cutReview(cuts: appliedRanges.map { .init(start: $0.0, end: $0.1) },
                before: originalMap, after: try TimelineMap(sourceSequence: timeline.sourceSequence, sourceDurations: full),
                frameRate: store.project.exportSettings.frameRate.rawValue)
        }
        if removed > 0 {
            try store.replaceTimeline(with: timeline, actionName: "AI 剪辑")
            timelineActivity.committedCuts(appliedRanges, duration: duration, revision: store.timelineRevision)
        }
        let applied = appliedRanges.reversed().map { ["start": $0.0, "end": $0.1] }
        let sourceSpans = appliedRanges.reversed().flatMap { start, end in
            originalMap.segments.compactMap { segment -> [String: Any]? in
                let a = max(start, segment.outputStart), b = min(end, segment.outputEnd)
                guard b > a else { return nil }
                var row: [String: Any] = ["segmentId": segment.id.uuidString, "start": a, "end": b,
                    "sourceStart": segment.sourceStart + (a - segment.outputStart) * segment.playbackRate,
                    "sourceEnd": segment.sourceStart + (b - segment.outputStart) * segment.playbackRate]
                if let media = segment.media { row["mediaPath"] = media.path }
                else { row["sourceId"] = segment.sourceID.uuidString }
                return row
            }
        }
        recordDiagnostics("timeline.cut.applied", turn: currentTurn, fields: [
            "appliedRanges": applied, "sourceSpans": sourceSpans, "outputDuration": duration,
            "removedSeconds": removedSeconds, "cutReview": cutReview,
        ])
        let nextRevision = try AgentTimelineAccess.revision(store.project)
        cutRevisions.remember(nextRevision, project: store.project, durations: full)
        return ["removed": removed, "removedSeconds": removedSeconds, "outputDuration": duration,
                "appliedRanges": applied, "sourceSpans": sourceSpans, "cutReview": cutReview,
                "revision": nextRevision]
    }

    func removeClips(_ ids: [UUID]) throws -> [String: Any] {
        let store = try editingStore()
        guard !ids.isEmpty else { throw BridgeError(message: "ids are required (from timeline.get).") }
        let wanted = Set(ids)
        var t = store.project.timeline
        let removedVisual = t.animationClips.contains { wanted.contains($0.id) }
            || t.stickerClips.contains { wanted.contains($0.id) }
            || t.videoClips.contains { wanted.contains($0.id) }
        let before = t.zoomClips.count + t.screenMotionClips.count + t.cameraMotionClips.count + t.mosaicClips.count + t.animationClips.count
            + t.stickerClips.count + t.videoClips.count + t.audioClips.count + t.subtitleCues.count
        try t.removeMotionClips(
            zooms: Set(t.zoomClips.lazy.map(\.id).filter(wanted.contains)),
            screens: Set(t.screenMotionClips.lazy.map(\.id).filter(wanted.contains)),
            cameras: Set(t.cameraMotionClips.lazy.map(\.id).filter(wanted.contains)),
            defaultReturn: store.project.motion.defaultZoomTransitionDuration
        )
        t.mosaicClips.removeAll { wanted.contains($0.id) }
        t.animationClips.removeAll { wanted.contains($0.id) }
        t.stickerClips.removeAll { wanted.contains($0.id) }
        t.videoClips.removeAll { wanted.contains($0.id) }
        t.audioClips.removeAll { wanted.contains($0.id) }
        t.subtitleCues.removeAll { wanted.contains($0.id) }
        var removed = before - (t.zoomClips.count + t.screenMotionClips.count + t.cameraMotionClips.count + t.mosaicClips.count + t.animationClips.count
            + t.stickerClips.count + t.videoClips.count + t.audioClips.count + t.subtitleCues.count)
        let full = recordingDurations()
        if !full.isEmpty, case let .edited(segments) = t.sourceSequence {
            for segment in segments where wanted.contains(segment.id) {
                t = try ProjectTimelineEditing.removePrimarySegment(
                    from: t, segmentID: segment.id, sourceDurations: full,
                    defaultTransitionDuration: store.project.motion.defaultZoomTransitionDuration)
                removed += 1
            }
        }
        guard removed == wanted.count else {
            throw BridgeError(message: "Some clips are missing or unavailable. Nothing was removed. Read timeline_get again.")
        }
        if removedVisual { t.organizeVisualLayers() }
        let previous = store.project.timeline
        try store.replaceTimeline(with: t, actionName: "AI 删除片段")
        timelineActivity.locateClips(wanted, in: store, durations: full, removedFrom: previous)
        return ["removed": removed]
    }

    func pointerEvents(from: Double?, to: Double?, kinds: [String]) -> [[String: Any]] {
        guard let store, !recordingDurations().isEmpty,
              let map = try? TimelineMap(sourceSequence: store.project.timeline.sourceSequence,
                                         sourceDurations: recordingDurations()) else { return [] }
        let wantsClicks = kinds.contains("click")
        let wantsMoves = kinds.contains("move")
        var result: [[String: Any]] = []
        for segment in map.mapPointerEventSegments(eventsBySource: pointerEventsBySource()) {
            var lastMove = -1.0
            for event in segment.events {
                let click = event.kind != PointerEventKind.move
                let time = event.time
                guard (click && wantsClicks) || (!click && wantsMoves) else { continue }
                if let from, time < from { continue }
                if let to, time > to { break }
                if !click {
                    guard time - lastMove >= 0.5 else { continue }
                    lastMove = time
                }
                result.append([
                    "t": (time * 100).rounded() / 100,
                    "kind": click ? "click" : "move",
                    "x": (event.location.x * 1000).rounded() / 1000,
                    "y": (event.location.y * 1000).rounded() / 1000,
                    "source": segment.sourceID.uuidString,
                    "segmentId": segment.id.uuidString,
                ])
                if result.count >= 600 { return result }
            }
        }
        return result
    }

    static let settingKeys = ["canvas", "camera", "audio", "motion", "cursorStyle", "exportSettings"]

    func canvasReview(_ params: [String: Any]) async throws -> [String: Any] {
        let store = try editingStore()
        let project = store.project
        guard let prepared = playback?.preparedMedia,
              prepared.request.sourceSequence.withoutSceneStyles == project.timeline.sourceSequence.withoutSceneStyles,
              prepared.request.matchesPreparationManifests(project),
              let package = projectPackageURL(), let workspace = workspaceURL else {
            throw BridgeError(message: "Media for the current project is still preparing.")
        }
        let revision = try AgentTimelineAccess.revision(project)
        if let supplied = params["revision"], supplied as? String != revision {
            throw BridgeError(message: "Stale revision. Read the current timeline before comparing frames.")
        }
        let times = try AgentCanvasReview.times(params["times"], duration: prepared.outputDuration)
        let items = times.map { AgentCanvasReview.Item(outputTime: $0,
            sample: SpeechScreenReview.sample(at: $0, media: prepared.composition)) }
        timelineActivity.resolve(times.map { .init(start: $0, end: $0) })
        let call = AgentOperationLog.callID
        let sheet = try await AgentCanvasReview.render(items) { [weak liveProgress] completed in
            if let call { liveProgress?.measured(call, completed: completed, total: items.count) }
        }
        try Task.checkCancellation()
        guard self.store === store, store.project == project, projectPackageURL() == package,
              playback?.preparedMedia?.generation == prepared.generation, workspaceURL == workspace else {
            throw BridgeError(message: "Project changed during screen review. Read the current timeline and retry.")
        }
        let path = workspace.appendingPathComponent("preview-source-\(UUID().uuidString).jpg")
        try sheet.jpeg.write(to: path, options: .atomic)
        cutRevisions.remember(revision, project: project, durations: recordingDurations())
        if sheet.actualTimes.contains(where: { $0 == nil }) {
            timelineActivity.resolve(times.enumerated().compactMap { index, time in
                sheet.actualTimes[index] == nil ? nil : .init(start: time, end: time)
            })
        }
        let frames = items.enumerated().map { index, item -> [String: Any] in
            var row: [String: Any] = ["index": index + 1, "time": item.outputTime]
            if let sample = item.sample, let actual = sheet.actualTimes[index] {
                row["segmentId"] = sample.segment.uuidString
                row["sourceTime"] = sample.time
                row["decodedSourceTime"] = actual
            } else {
                row["unavailable"] = true
            }
            return row
        }
        return ["revision": revision, "view": "source", "path": path.path, "columns": sheet.columns,
                "available": sheet.actualTimes.compactMap { $0 }.count, "frames": frames,
                "basis": "Primary source samples in request order, not composited. Labels are requested output seconds. Check N/A, geometry, overlays and exact cuts with canvas_snapshot."]
    }

    func canvasSnapshot(_ params: [String: Any]) async throws -> [String: Any] {
        let allowed = Set(["time", "view", "maxDimension"])
        guard Set(params.keys).isSubset(of: allowed) else {
            throw BridgeError(message: "canvas_snapshot accepts time, view (canvas/source), and maxDimension.")
        }
        for key in ["time", "maxDimension"] where params[key] != nil && !(params[key] is NSNumber) {
            throw BridgeError(message: "\(key) must be a number.")
        }
        let store = try editingStore()
        let project = store.project
        guard let prepared = playback?.preparedMedia,
              prepared.request.sourceSequence.withoutSceneStyles == project.timeline.sourceSequence.withoutSceneStyles,
              prepared.request.matchesPreparationManifests(project),
              let canvas = canvasSize(), canvas.width > 0, canvas.height > 0,
              let package = projectPackageURL(), let workspace = workspaceURL else {
            throw BridgeError(message: "Media for the current project is still preparing.")
        }
        let requested = (params["time"] as? NSNumber)?.doubleValue ?? playback?.outputTime ?? 0
        let maxDimension = (params["maxDimension"] as? NSNumber)?.doubleValue ?? 1280
        let view = params["view"] as? String ?? "canvas"
        guard requested.isFinite, requested >= 0, requested <= prepared.outputDuration,
              maxDimension.isFinite, maxDimension >= 64, maxDimension <= 8192,
              ["canvas", "source"].contains(view) else {
            throw BridgeError(message: "time must be within the program; view is canvas/source; maxDimension is 64...8192 pixels.")
        }
        let time = min(requested, prepared.outputDuration.nextDown)
        timelineActivity.resolve([.init(start: time, end: time)])
        let revision = try AgentTimelineAccess.revision(project)
        let durations = recordingDurations()
        let backgrounds = Dictionary(uniqueKeysWithValues: project.sceneBackgroundSources.compactMap { source -> (String, URL)? in
            guard let key = source.sceneResourceKey, let url = snapshotWallpaperURL(source) else { return nil }
            return (key, url)
        })
        let cursors: [CursorAssetID: CursorRenderSource] = view == "source"
            ? [:]
            : CursorAssetLibrary.renderSourcesByAssetID
        let name = "preview-\(view)-\(revision.prefix(12))-\(UUID().uuidString).png"
        let path = workspace.appendingPathComponent(name)
        let renderer = AgentCanvasSnapshot(project: project, media: prepared.composition, canvas: canvas,
            backgrounds: backgrounds, cursors: cursors, package: package)
        let task = Task.detached(priority: .userInitiated) {
            let result = try await renderer.render(at: time, sourceOnly: view == "source", maxDimension: maxDimension)
            try Task.checkCancellation()
            guard let png = NSBitmapImageRep(cgImage: result.image).representation(using: .png, properties: [:]) else {
                throw BridgeError(message: "Could not encode the snapshot.")
            }
            try png.write(to: path, options: .atomic)
            return result
        }
        let snapshot = try await withTaskCancellationHandler { try await task.value } onCancel: {
            renderer.cancel(); task.cancel()
        }
        try Task.checkCancellation()
        guard self.store === store, projectPackageURL() == package else {
            try? FileManager.default.removeItem(at: path)
            throw BridgeError(message: "The open project changed during the snapshot.")
        }
        let screen = snapshot.scene.screen
        func point(_ value: CompositionPoint) -> [String: Double] { ["x": value.x, "y": value.y] }
        func rect(_ value: CompositionRect) -> [String: Double] {
            ["x": value.x, "y": value.y, "width": value.width, "height": value.height]
        }
        let content = screen.sourceContentRect
        let contentCorners = [CompositionPoint(x: content.x, y: content.y),
            CompositionPoint(x: content.x + content.width, y: content.y),
            CompositionPoint(x: content.x + content.width, y: content.y + content.height),
            CompositionPoint(x: content.x, y: content.y + content.height)]
        var result: [String: Any] = ["path": path.path, "width": snapshot.image.width, "height": snapshot.image.height,
            "view": view, "requestedTime": requested, "time": time, "revision": revision,
            "projectChangedDuringRead": store.project != project, "segmentId": snapshot.segmentID.uuidString,
            "geometry": ["canvasWidth": snapshot.scene.canvasSize.width, "canvasHeight": snapshot.scene.canvasSize.height,
                         "recordingCrop": ["x": screen.sourceCrop.x, "y": screen.sourceCrop.y,
                                           "width": screen.sourceCrop.width, "height": screen.sourceCrop.height],
                         "screenQuad": screen.projectedQuad.corners.map(point),
                         "contentQuad": contentCorners.compactMap { screen.projectedQuad.project($0, from: screen.projectionRect) }.map(point),
                         "coordinates": "Canvas pixel coordinates, top-left origin. source view is the uncropped recording; zoom/highlight coordinates use that recording, not the canvas."] as [String: Any]]
        if let camera = snapshot.scene.camera { result["cameraRect"] = rect(camera.rect) }
        if view == "canvas", let subtitle = snapshot.scene.subtitle {
            let size = CGSize(width: snapshot.scene.canvasSize.width, height: snapshot.scene.canvasSize.height)
            if let bounds = SubtitleRasterizer.boxRect(for: subtitle, canvasSize: size) {
                result["subtitleRestingRect"] = ["x": bounds.minX, "y": bounds.minY,
                                                 "width": bounds.width, "height": bounds.height]
                result["subtitleCueId"] = subtitle.cueID.uuidString
            }
        }
        if let sourceID = snapshot.sourceID { result["sourceId"] = sourceID.uuidString }
        if let actual = snapshot.decodedSourceTime { result["decodedSourceTime"] = actual }
        if self.store === store { cutRevisions.remember(revision, project: project, durations: durations) }
        return result
    }

    func handleTimelineAndMotion(_ method: String, _ p: [String: Any], store: EditorStore, duration: TimeInterval, placed: @escaping (UUID) -> Void, num: (String) -> Double?) async throws -> Any? {
        switch method {
        case "timeline.insertBlack":
            let source = recordingDurations()
            guard !source.isEmpty else { throw BridgeError(message: "The project media is not ready yet.") }
            let start = min(max(num("start") ?? 0, 0), duration)
            if let id = try await store.insertBlackOnMainTrack(at: start, duration: max(num("duration") ?? 2, 0.2), sourceDurations: source) {
                placed(id)
            }
            return ["ok": true, "start": start]
        case "marker.add":
            return try AgentTimelineAccess.addMarker(p, to: store, durations: recordingDurations())
        case "timeline.get":
            if currentTurn != nil, let call = AgentOperationLog.callID {
                timelineActivity.surveyed(call: call, revision: store.timelineRevision, duration: duration)
            }
            let description = try timelineDescription()
            if let token = description["revision"] as? String {
                cutRevisions.remember(token, project: store.project, durations: recordingDurations())
            }
            return description
        case "timeline.inspect":
            var ids: Set<UUID>?
            if let value = p["ids"] {
                guard let raw = value as? [String], raw.allSatisfy({ UUID(uuidString: $0) != nil }) else {
                    throw BridgeError(message: "ids must be an array of timeline UUIDs.")
                }
                ids = Set(raw.compactMap(UUID.init(uuidString:)))
            }
            let durations = recordingDurations()
            let result = try AgentTimelineAccess.inspect(project: store.project, durations: durations, ids: ids)
            if let token = result["revision"] as? String {
                cutRevisions.remember(token, project: store.project, durations: durations)
            }
            if let ids { timelineActivity.locateClips(ids, in: store, durations: durations) }
            else if currentTurn != nil, let call = AgentOperationLog.callID {
                timelineActivity.surveyed(call: call, revision: store.timelineRevision, duration: duration)
            }
            return result
        case "timeline.update":
            guard let changes = p["changes"] as? [[String: Any]] else { throw BridgeError(message: "changes [{id,patch}] is required.") }
            let original = store.project
            let ids = Set(changes.compactMap { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) })
            timelineActivity.locateClips(ids, in: store, durations: recordingDurations(), inspecting: true)
            var videoEnds: [String: Double] = [:]
            for change in changes {
                guard let id = (change["id"] as? String).flatMap(UUID.init(uuidString:)),
                      let clip = original.timeline.videoClips.first(where: { $0.id == id }),
                      let patch = change["patch"] as? [String: Any] else { continue }
                let path = patch["sourcePath"] as? String ?? clip.sourcePath
                if path != clip.sourcePath || (clip.sourceFileEnd == nil && !Set(patch.keys).isDisjoint(with: ["timing", "sourceStart", "playbackRate"])) {
                    if videoEnds[path] == nil { videoEnds[path] = try await OverlayVideoSource.end(of: ProjectFiles.url(path)) }
                }
            }
            guard self.store === store, store.interaction == nil, store.project == original else { throw RecordingImportError.changed }
            let next = try AgentTimelineAccess.updated(project: original, changes: changes, durations: recordingDurations(), videoFileEnds: videoEnds)
            try store.replaceTimeline(with: next, actionName: appLocalized("AI 编辑"))
            timelineActivity.locateClips(ids, in: store, durations: recordingDurations())
            return try AgentTimelineAccess.inspect(project: store.project, durations: recordingDurations(), ids: ids)
        case "timeline.addSticker":
            guard let path = p["path"] as? String, let start = num("start"), let end = num("end"),
                  start.isFinite, end.isFinite, start >= 0, end > start, end <= duration,
                  MediaAssetKind.kind(forExtension: URL(fileURLWithPath: path).pathExtension) == .image,
                  FileManager.default.fileExists(atPath: ProjectFiles.resolve(path)) else {
                throw BridgeError(message: "A readable local image path and start/end within the program are required.")
            }
            let portable = try store.importAssetForPlacement(path).path
            var t = store.project.timeline
            var clip = StickerClip(timing: .init(startTime: start, duration: end - start), relativePath: portable,
                position: .init(x: num("x") ?? 0.5, y: num("y") ?? 0.5), width: num("width") ?? 0.38)
            clip.layerIndex = t.visualLayer(for: clip.timing)
            if let opacity = num("opacity") { clip.opacity = opacity }
            t.stickerClips.append(clip)
            t.organizeVisualLayers()
            try store.replaceTimeline(with: t, actionName: appLocalized("添加贴图"))
            placed(clip.id)
            return ["id": clip.id.uuidString, "value": try AgentTimelineAccess.object(clip)] as [String: Any]
        case "timeline.addAudio":
            guard let path = p["path"] as? String else { throw BridgeError(message: "path is required") }
            let asset = try store.importAssetForPlacement(path)
            let kind = AudioClipKind(rawValue: p["kind"] as? String ?? "") ?? .music
            let start = min(max(num("start") ?? 0, 0), max(duration - 0.25, 0))
            let id = try Self.insertedAudio(path: ProjectFiles.resolve(asset.path), at: start, kind: kind, in: store.project.timeline)?.id
                ?? store.addAudioClip(sourcePath: asset.path, kind: kind, at: start, outputDuration: duration)
            if num("volume") != nil || num("fadeIn") != nil || num("fadeOut") != nil {
                var timeline = store.project.timeline
                if let i = timeline.audioClips.firstIndex(where: { $0.id == id }) {
                    if let v = num("volume") { timeline.audioClips[i].volume = v }
                    if let f = num("fadeIn") { timeline.audioClips[i].fadeIn = f }
                    if let f = num("fadeOut") { timeline.audioClips[i].fadeOut = f }
                    try store.replaceTimeline(with: timeline, actionName: "AI 调整音频")
                }
            }
            placed(id)
            return id.uuidString
        case "timeline.addVideo":
            guard let path = p["path"] as? String else { throw BridgeError(message: "path is required") }
            guard AgentTimelineAccess.legacyVideoCameraFields.isDisjoint(with: p.keys) else {
                throw BridgeError(message: "Edit camera appearance on the recording or its segment.")
            }
            let appearance = try AgentTimelineAccess.VideoPlacementAppearance(parameters: p)
            let asset = try store.importAssetForPlacement(path)
            let id = try await store.addVideoClip(sourcePath: asset.path, at: num("start") ?? 0, outputDuration: duration) { clip in
                appearance.apply(to: &clip)
                if let w = num("width") { clip.width = w }
                if let x = num("x") { clip.position.x = x }
                if let y = num("y") { clip.position.y = y }
                if let v = num("volume") { clip.volume = v }
            }
            placed(id)
            return id.uuidString
        case "timeline.cut":
            if p["analysisId"] != nil || p["wordRanges"] != nil || p["pauses"] != nil || p["pauseGroups"] != nil || p["tightenPausesIn"] != nil {
                return try await cutAnalyzedSpeech(p)
            }
            return try await cutRanges(p["ranges"] as? [[String: Any]] ?? [], revision: p["revision"])
        case "timeline.remove":
            guard let rawIDs = p["ids"] as? [String], !rawIDs.isEmpty else {
                throw BridgeError(message: "ids must be a non-empty array of timeline UUID strings (from timeline_get).")
            }
            var parsed: [UUID] = []
            for raw in rawIDs {
                guard let id = UUID(uuidString: raw) else {
                    throw BridgeError(message: "Invalid timeline clip UUID '\(raw)'; nothing was removed.")
                }
                parsed.append(id)
            }
            timelineActivity.locateClips(Set(parsed), in: store, durations: recordingDurations(), inspecting: true)
            return try removeClips(parsed)
        case "pointer.events":
            return pointerEvents(from: num("from"), to: num("to"), kinds: p["kinds"] as? [String] ?? ["click"])
        case "zoom.add":
            guard let rawStart = num("start"), let rawEnd = num("end") else {
                throw BridgeError(message: "start and end (output seconds, end > start) are required.")
            }
            let clampedStart = max(rawStart, 0), clampedEnd = min(rawEnd, duration)
            guard clampedEnd > clampedStart else {
                throw BridgeError(message: "start and end must overlap the program with end > start.")
            }
            let motion = store.project.motion
            let target: ZoomTarget
            if let value = p["target"] {
                guard let raw = value as? String, let selected = ZoomTarget(rawValue: raw) else {
                    throw BridgeError(message: "target must be recording or overlayVideo.")
                }
                target = selected
            } else {
                target = .recording
            }
            let transition = num("transition") ?? motion.defaultZoomTransitionDuration
            let clip = ZoomAnimationClip(
                startTime: clampedStart, endTime: clampedEnd,
                scale: min(max(num("scale") ?? motion.defaultZoomScale ?? 1.6, 1.05), 4),
                focus: NormalizedPoint(x: min(max(num("x") ?? 0.5, 0), 1), y: min(max(num("y") ?? 0.5, 0), 1)),
                easing: motion.defaultZoomEasing, enterDuration: transition, exitDuration: transition, target: target)
            try store.insertZoom(clip, actionName: "AI 添加缩放")
            placed(clip.id)
            return ["id": clip.id.uuidString, "start": clip.startTime, "end": clip.endTime]
        case "motion3d.add":
            guard let rawStart = num("start"), let rawEnd = num("end") else {
                throw BridgeError(message: "start and end (output seconds, end > start) are required.")
            }
            let clampedStart = max(rawStart, 0), clampedEnd = min(rawEnd, duration)
            guard clampedEnd > clampedStart else {
                throw BridgeError(message: "start and end must overlap the program with end > start.")
            }
            let lead = num("leadIn") ?? store.project.motion.defaultZoomTransitionDuration
            let target = ScreenMotionState(
                position: NormalizedPoint(x: num("x") ?? 0.5, y: num("y") ?? 0.5),
                scale: num("scale") ?? 0.9,
                rotationX: num("rotationX") ?? 0, rotationY: num("rotationY") ?? -14, rotationZ: num("rotationZ") ?? 0,
                perspective: num("perspective") ?? 0.65)
            let clip = ScreenMotionClip(
                timing: TransitionTiming(startTime: clampedStart, duration: clampedEnd - clampedStart,
                                         leadInDuration: lead, easing: store.project.motion.defaultZoomEasing,
                                         returnDuration: lead),
                target: target)
            try store.insertScreenMotion(clip, actionName: "AI 添加 3D 运镜")
            placed(clip.id)
            return ["id": clip.id.uuidString, "start": clip.timing.startTime, "end": clip.timing.endTime]
        case "highlight.add":
            guard let rawStart = num("start"), let rawEnd = num("end") else {
                throw BridgeError(message: "start and end (output seconds, end > start) are required.")
            }
            let clampedStart = max(rawStart, 0), clampedEnd = min(rawEnd, duration)
            guard clampedEnd > clampedStart else {
                throw BridgeError(message: "start and end must overlap the program with end > start.")
            }
            let style: MosaicEffectStyle = (p["style"] as? String) == "blur" ? .blur : .spotlight
            var clip = MosaicClip(
                timing: OverlayTiming(startTime: clampedStart, duration: clampedEnd - clampedStart),
                sourceRect: NormalizedOverlayRect(x: num("x") ?? 0.35, y: num("y") ?? 0.39,
                                                  width: num("width") ?? 0.3, height: num("height") ?? 0.22).clamped(),
                style: style,
                transitionStyle: .smooth)
            if let dim = num("dim") { clip.spotlightDimming = min(max(dim, 0), 0.9) }
            var timeline = store.project.timeline
            timeline.mosaicClips.append(clip)
            try store.replaceTimeline(with: timeline, actionName: style == .blur ? "AI 添加柔化" : "AI 添加聚光")
            placed(clip.id)
            return ["id": clip.id.uuidString]
        case "template.read":
            return try MotionTemplateLibrary.read(p["path"] as? String, includeSource: p["includeSource"] as? Bool ?? false)
        case "html.create":
            let html: String
            var template: URL?
            switch (p["html"] as? String, p["templatePath"] as? String) {
            case let (page?, nil): html = page
            case let (nil, path?):
                let url = try MotionTemplateLibrary.file(path)
                guard HTMLMotion.isHTMLMotion(url.path) else { throw CocoaError(.fileReadInvalidFileName) }
                template = url
                html = try String(contentsOf: url, encoding: .utf8)
            default: throw BridgeError(message: "Supply one of html or templatePath.")
            }
            let length = max(num("duration") ?? HTMLMotion.declaredDuration(in: html) ?? 3, 0.2)
            let start = try motionStart(p, length: length, duration: duration, store: store)
            if (p["placement"] as? String) == "main", try HTMLMotion.declaredCameraSlot(in: html)?.source == .mainTrack {
                throw BridgeError(message: "A mainTrack camera slot needs the video under it. Use placement: overlay with a full-frame background.")
            }
            let file = try HTMLMotionEditing.create(name: (p["name"] as? String) ?? "", html: html,
                copy: (p["copy"] as? Bool) ?? false, template: template, timeline: store.project.timeline,
                library: try projectAssets(), allowNewLocalSounds: p["allowNewLocalSounds"] as? Bool ?? true)
            let url = file.url
            let name = (file.entry.name as NSString).deletingPathExtension
            var temporarySound: URL?
            defer { if let temporarySound { try? FileManager.default.removeItem(at: temporarySound) } }
            func requestedSound() throws -> URL? {
                if let path = p["soundPath"] as? String {
                    let local = ProjectFiles.url(path)
                    guard ProjectFiles.exists(path), MediaAssetKind.kind(forExtension: local.pathExtension) == .audio else {
                        throw BridgeError(message: "soundPath must be a downloaded or imported local audio file.")
                    }
                    return local
                } else if let raw = p["sound"], JSONSerialization.isValidJSONObject(raw) {
                    let events = try JSONDecoder().decode([SoundSynth.Event].self, from: JSONSerialization.data(withJSONObject: raw))
                    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("dogsc-sound-\(UUID().uuidString).m4a")
                    try SoundSynth.render(events, length: length, to: temp)
                    temporarySound = temp
                    return temp
                }
                return nil
            }
            if (p["placement"] as? String) == "main" {
                let source = recordingDurations()
                guard !source.isEmpty else { throw BridgeError(message: "The project media is not ready yet.") }
                if file.reused, let existing = Self.insertedSegment(motionPath: url.path, at: start, in: store.project.timeline) {
                    var actualDuration = length
                    if case let .edited(segments) = store.project.timeline.sourceSequence {
                        actualDuration = segments.first(where: { $0.id == existing })?.outputDuration ?? length
                    }
                    return ["path": url.path, "segmentId": existing.uuidString, "start": start, "duration": actualDuration,
                            "note": "This motion is already on the main track here; nothing was added."] as [String: Any]
                }
                store.importMediaAssets([url])
                let id = try await store.insertHTMLMotionOnMainTrack(
                    path: url.path, name: name, at: start, duration: length,
                    usesFrameStyle: (p["framed"] as? Bool) ?? false, sound: try requestedSound(), sourceDurations: source)
                placed(id)
                return ["path": url.path, "segmentId": id.uuidString, "start": start, "duration": length] as [String: Any]
            }
            let overlayStart = EditorStore.animationStart(start, outputDuration: duration)
            if file.reused, let existing = Self.insertedOverlay(motionPath: url.path, at: overlayStart, in: store.project.timeline) {
                return ["path": url.path, "clipId": existing.id.uuidString, "start": existing.timing.startTime,
                        "duration": existing.timing.duration, "note": "This motion is already placed here; nothing was added."] as [String: Any]
            }
            store.importMediaAssets([url])
            let id = try store.addAnimation(sourcePath: ProjectFiles.portable(url.path), at: start, outputDuration: duration,
                requestedDuration: length, position: .init(x: num("x") ?? 0.5, y: num("y") ?? 0.5), width: num("width"), sound: try requestedSound())
            guard let timing = store.project.timeline.animationClips.first(where: { $0.id == id })?.timing else {
                throw BridgeError(message: "Could not resolve the placed motion.")
            }
            placed(id)
            return ["path": url.path, "clipId": id.uuidString, "start": timing.startTime, "duration": timing.duration] as [String: Any]
        case "html.update":
            guard let html = p["html"] as? String else { throw BridgeError(message: "html is required") }
            let id: UUID?
            if let raw = p["id"] {
                guard let value = raw as? String, let parsed = UUID(uuidString: value) else {
                    throw BridgeError(message: "id must be a current clip or asset UUID.")
                }
                id = parsed
            } else { id = nil }
            let result = try HTMLMotionEditing.update(id: id, path: p["path"] as? String,
                html: html, store: store, library: try projectAssets(),
                allowNewLocalSounds: p["allowNewLocalSounds"] as? Bool ?? true)
            timelineActivity.locateClips(result.affectedClipIDs, in: store, durations: recordingDurations())
            return ["path": result.path, "assetId": result.assetID.uuidString, "unchanged": result.unchanged] as [String: Any]
        case "html.preview":
            guard let path = p["path"] as? String, let workspace = workspaceURL else { throw BridgeError(message: "path is required") }
            let resolved = ProjectFiles.resolve(path)
            let times = (p["times"] as? [NSNumber])?.map(\.doubleValue) ?? [0.3, 1, 2]
            var outputs: [String] = []
            let context = Self.previewContext
            var overrides: [String: AnimationPropertyValue] = [:]
            for (key, value) in p["params"] as? [String: Any] ?? [:] {
                if let s = value as? String { overrides[key] = s.hasPrefix("#") ? HexColor(s).map { .color($0) } ?? .string(s) : .string(s) }
                else if let n = value as? NSNumber { overrides[key] = .number(n.doubleValue) }
            }
            let canvas = canvasSize() ?? CGSize(width: 1920, height: 1080)
            let scale = min(1280 / max(canvas.width, 1), 1280 / max(canvas.height, 1), 1)
            let size = CGSize(width: (canvas.width * scale).rounded(), height: (canvas.height * scale).rounded())
            let baseName = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            for (index, time) in times.prefix(8).enumerated() {
                try Task.checkCancellation()
                defer {
                    if let call = AgentOperationLog.callID {
                        liveProgress?.measured(call, completed: index + 1, total: min(times.count, 8))
                    }
                }
                guard let image = await HTMLMotion.image(path: resolved, properties: overrides, time: time, pixelSize: size) else { continue }
                let imageBox = SendableCIImageBox(value: image)
                let out = workspace.appendingPathComponent("preview-\(baseName)-\(String(format: "%.2f", time)).png")
                let wrote = try await Task.detached(priority: .userInitiated) {
                    guard let cg = context.createCGImage(imageBox.value, from: CGRect(origin: .zero, size: size)),
                          let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
                        return false
                    }
                    try png.write(to: out, options: .atomic)
                    return true
                }.value
                if wrote { outputs.append(out.path) }
            }
            return outputs
        case "canvas.snapshot":
            return try await canvasSnapshot(p)
        case "canvas.review":
            return try await canvasReview(p)
        default:
            return nil
        }
    }
}
