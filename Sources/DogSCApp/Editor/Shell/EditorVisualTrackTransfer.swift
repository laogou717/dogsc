import AppKit
import AVFoundation
import RecorderCore
import SwiftUI

extension EditorTimelineView {
    func canMoveVisualToMain(_ id: UUID) -> Bool {
        guard let clip = TransferableVisualClip.find(id, in: editorStore.project.timeline) else { return false }
        if case let .animation(c) = clip { return HTMLMotion.isHTMLMotion(c.sourcePath) }
        return true
    }

    /// Cross-track intent only belongs to a clip body. Endpoints keep their
    /// original trim/retime session, regardless of vertical pointer movement.
    func updatePrimaryVisualTransfer(_ press: PrimarySegmentPointerSession, location: CGPoint,
                                     translation: CGSize) -> Bool {
        let alreadyLifting = primaryVisualTransferTarget != nil && draggedPrimarySegmentID == press.segment.id
        let wantsLift: Bool = if alreadyLifting {
            location.y < primaryLaneTop
        } else {
            // Require a deliberate upward pull out of the primary lane so a
            // fast horizontal reorder with a slight upward drift never hijacks
            // into vertical layer transfer.
            location.y < primaryLaneTop - 6
                && (translation.height < -24
                    || (translation.height < -14 && abs(translation.height) > abs(translation.width) * 0.75))
        }
        guard press.edge == nil, primaryDisplaySegments.count > 1,
              !selectedPrimarySegmentIDs.contains(press.segment.id) || selectedPrimarySegmentIDs.count <= 1,
              wantsLift else {
            if primaryVisualTransferTarget != nil { endPrimarySegmentDrag(); primaryVisualDropLane = nil }
            return false
        }
        guard beginTimelineGesture(.primaryMove(press.segment.id)) else { return false }
        if !alreadyLifting {
            if draggedPrimarySegmentID == nil {
                selectPrimarySegment(press.segment.id)
                playbackController.pause(revealingPlayhead: false)
            }
            interactionMotion.pickup = nil
            interactionMotion.cancelRemap()
            draggedPrimarySegmentID = press.segment.id
            primaryReorderDraft = nil
            primaryReorderPreviewTimeline = nil
        }
        let wanted = magneticTime(min(max(press.segment.outputStart
            + Double(translation.width / max(press.laneWidth, 1)) * press.duration, 0), press.duration),
            width: press.laneWidth, duration: press.duration)
        let latestStart = max(press.duration - press.segment.outputDuration * 2, 0)
        let time = min(max(wanted, 0), latestStart)
        if primaryVisualTransferTime != time { primaryVisualTransferTime = time }
        // Keep the same pickup while leaving and re-entering the main row.
        // Recapturing the source after it moved would pick up its neighbour.
        let scale = press.laneWidth / max(press.duration, 0.001)
        let card = interactionMotion.surface?.move(
            id: press.segment.id, frame: primaryFrame(press.segment, scale: scale), hue: .primary,
            offset: translation, target: CGPoint(x: time * scale, y: location.y),
            caption: timelineTimestamp(time), cursor: location.x, transferring: true) == true
        if primaryPickedUp != card { primaryPickedUp = card }
        if !card {
            primarySegmentDragTranslation = translation.width
            primaryVisualTransferOffsetY = translation.height
        }
        var target = EditorDropLane.newLayer
        var hovered: TimelineLane?
        for lane in upperLanes where location.y >= laneTop(lane) && location.y < laneTop(lane) + laneHeight(lane) {
            switch lane {
            case let .layer(n), let .titles(n):
                target = .layer(n)
                hovered = laneSummary.destinationRow(layer: n, title: press.segment.media?.titleSceneID != nil)
            case .groupHeader(.layers), .moreLayers: hovered = lane
            default: break
            }
        }
        if primaryVisualDropLane != hovered { primaryVisualDropLane = hovered }
        if primaryVisualTransferTarget != target { primaryVisualTransferTarget = target }
        return true
    }

    func placePrimaryVisualOnOverlay(_ id: UUID, at time: TimeInterval, target: EditorDropLane, copy: Bool) {
        guard visualTransferTask == nil else { return }
        let layer: Int? = if case let .layer(n) = target { n } else { nil }
        let original = editorStore.project.timeline
        let package = ProjectFiles.package
        visualTransferTask = Task { @MainActor in
            defer { visualTransferTask = nil }
            do {
                let segment = try TimelineMap(sourceSequence: original.sourceSequence, sourceDurations: sourceDurations)
                    .segments.first { $0.id == id }
                if segment?.media?.stillRole != nil, let package {
                    try await FreezeFrameMedia.prepareTail(in: package)
                }
                let videoEnd: Double?
                let recordingInfo: VisualTrackTransfer.RecordingOverlayInfo?
                if let media = segment?.media {
                    recordingInfo = nil
                    if media.imagePath == nil, media.motionPath == nil {
                        videoEnd = try await OverlayVideoSource.end(of: ProjectFiles.url(media.path))
                    } else { videoEnd = nil }
                } else if let segment, let source = editorStore.project.source(segment.sourceID) {
                    videoEnd = nil
                    let (tracks, plan) = try await source.loadTracksAndPlan(includingCamera: false)
                    let size = tracks.screen.displaySize ?? CGSize(width: 1920, height: 1080)
                    let sound = VideoAudioAttachment.recordingAudio(plan: plan, audio: editorStore.project.audio)
                    recordingInfo = VisualTrackTransfer.RecordingOverlayInfo(
                        sourceID: segment.sourceID,
                        sourcePath: source.media.screen.relativePath,
                        fileDuration: plan.outputDuration,
                        aspect: Double(size.height / max(size.width, 1)),
                        recordingAudio: sound
                    )
                } else {
                    videoEnd = nil
                    recordingInfo = nil
                }
                try Task.checkCancellation()
                guard editorStore.project.timeline == original, ProjectFiles.package == package else { throw RecordingImportError.changed }
                let placedID = copy ? UUID() : id
                let timeline: ProjectTimeline
                if copy {
                    timeline = try VisualTrackTransfer.copyToOverlay(id, copyID: placedID, in: original,
                        sourceDurations: sourceDurations, newVideoCameraMode: AppPreferences.newVideoCameraMode(),
                        videoSourceEnd: videoEnd, recording: recordingInfo)
                } else {
                    timeline = try VisualTrackTransfer.moveToOverlay(id, at: time, layer: layer,
                        in: original, sourceDurations: sourceDurations,
                        defaultTransition: editorStore.project.motion.defaultZoomTransitionDuration,
                        newVideoCameraMode: AppPreferences.newVideoCameraMode(), videoSourceEnd: videoEnd,
                        recording: recordingInfo)
                }
                try editorStore.replaceTimeline(with: timeline, actionName: copy ? "复制到画面叠加" : "移到画面叠加")
                selectedPrimarySegmentIDs = []; multiSelection = []
                if timeline.animationClips.contains(where: { $0.id == placedID }) { editorStore.selection = .animation(placedID) }
                else if timeline.stickerClips.contains(where: { $0.id == placedID }) { editorStore.selection = .sticker(placedID) }
                else { editorStore.selection = .videoClip(placedID) }
                revealTransferredOverlay()
            } catch is CancellationError { }
            catch { reportVisualTransferError(error) }
        }
    }

    func moveVisualToMain(_ id: UUID, at time: TimeInterval) {
        guard visualTransferTask == nil, let clip = TransferableVisualClip.find(id, in: editorStore.project.timeline) else { return }
        let original = editorStore.project.timeline
        let durations = sourceDurations
        playbackController.pause(revealingPlayhead: false)
        visualTransferTask = Task { @MainActor in
            var generated: URL?
            var committed = false
            defer {
                visualTransferTask = nil
                if !committed, let generated { try? FileManager.default.removeItem(at: generated) }
            }
            do {
                guard let package = ProjectFiles.package else { throw CocoaError(.fileNoSuchFile) }
                let folder = package.appendingPathComponent("Inserted", isDirectory: true)
                let media: InsertedMedia
                switch clip {
                case let .video(c):
                    let duration = try await OverlayVideoSource.end(of: ProjectFiles.url(c.sourcePath))
                    media = InsertedMedia(path: c.sourcePath, fileDuration: duration,
                        name: URL(fileURLWithPath: c.sourcePath).deletingPathExtension().lastPathComponent,
                        sourceAspectRatio: 1 / max(c.aspect, 0.001))
                case let .animation(c):
                    guard HTMLMotion.isHTMLMotion(c.sourcePath) else { throw VisualTrackTransferError.unsupportedClip }
                    let length = max(c.timeOffset + c.timing.duration * c.playbackRate + 0.1, 0.2)
                    let file = try await StillVideoMaker.makeSolid(color: CGColor(gray: 0, alpha: 1), into: folder, duration: length)
                    generated = file
                    media = InsertedMedia(path: ProjectFiles.portable(file.path), fileDuration: length,
                        name: c.personalTitleName ?? c.titleScene.map { appLocalized($0.definition.name) }
                            ?? URL(fileURLWithPath: c.sourcePath).deletingPathExtension().lastPathComponent,
                        motionPath: c.sourcePath)
                case let .sticker(c):
                    let length = max(c.sourceStart + c.timing.duration * c.playbackRate, StillVideoMaker.fileDuration)
                    let file = try await StillVideoMaker.makeImageStandIn(into: folder, duration: length)
                    generated = file
                    guard let information = ImageMediaFrameCache.shared.information(at: ProjectFiles.url(c.relativePath)) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    media = InsertedMedia(path: ProjectFiles.portable(file.path), fileDuration: length,
                        name: URL(fileURLWithPath: c.relativePath).deletingPathExtension().lastPathComponent,
                        sourceAspectRatio: information.aspectRatio, imagePath: c.relativePath)
                }
                try Task.checkCancellation()
                guard editorStore.project.timeline == original else { throw RecordingImportError.changed }
                let timeline = try VisualTrackTransfer.moveToMain(id, media: media, at: time,
                    in: original, sourceDurations: durations)
                try editorStore.replaceTimeline(with: timeline, actionName: "移到主轨道")
                committed = true
                selectPrimarySegment(id)
            } catch is CancellationError { }
            catch { reportVisualTransferError(error) }
        }
    }

    func revealTransferredOverlay() {
        visibleTracks.insert(.overlays)
        setPostLane(.layers, visible: true)
        collapsedTimelineGroupsRaw = collapsedLaneGroups.subtracting([TimelinePostLane.layers.rawValue]).sorted().joined(separator: ",")
        showsAllOverlayLayers = true
    }

    func reportVisualTransferError(_ error: Error) {
        switch error {
        case VisualTrackTransferError.insufficientMainDuration:
            onError(appLocalized("主轨道剩余时长不足以容纳完整叠加片段，请先延长主轨道。"))
        case VisualTrackTransferError.unsupportedClip:
            onError(appLocalized("此片段不支持在主轨道与画面叠加之间移动。"))
        default: onError(appErrorDescription(error))
        }
    }

    @ViewBuilder func primaryVisualTransferHint() -> some View {
        if primaryVisualTransferTarget != nil,
           let segment = primaryDisplaySegments.first(where: { $0.id == draggedPrimarySegmentID }) {
            let viewport = clampedTimelineVisibleDocumentRange(width: timelineContentWidth)
            let scale = timelineContentWidth / max(timelineDuration, 0.001)
            let start = primaryVisualTransferTime * scale
            let lower = max(viewport.lowerBound, start)
            let upper = min(viewport.upperBound, start + segment.outputDuration * scale)
            let pitch = primaryVisualDropLane.map { laneHeight($0) } ?? rowPitch(for: .layer(0))
            let height = min(max(pitch - 6, 20), 32)
            let top = primaryVisualDropLane.map { laneTop($0) + (pitch - height) / 2 }
                ?? max(primaryLaneTop - height - 4, 2)
            ZStack(alignment: .topLeading) {
                if upper > lower {
                    TimelineRangePreview(hue: .overlay)
                        .frame(width: upper - lower, height: height)
                        .offset(x: lower)
                }
                TimelineInsertionNeedle(
                    x: min(max(start, viewport.lowerBound + 2), viewport.upperBound - 2),
                    height: height, viewport: viewport, label: appLocalized("移到画面叠加"), glyph: .stack)
            }
            .frame(width: timelineContentWidth, height: height, alignment: .topLeading)
            .offset(y: top)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}
