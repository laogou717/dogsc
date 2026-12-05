import AppKit
import Foundation
import RecorderCore
import SwiftUI

extension EditorTimelineView {
    func dismissCameraSyncSelection() {
        playbackController.cancelCameraSyncAudition()
        cameraSyncAnchorDrag = nil
        selectedCameraSyncAnchorID = nil
        NSApplication.shared.keyWindow?.makeFirstResponder(nil)
    }

    func removeCameraSyncAnchor(id: UUID) {
        playbackController.cancelCameraSyncAudition()
        var project = editorStore.project
        guard let sourceID = cameraSyncSourceID, var media = project.source(sourceID)?.media, var camera = media.camera else { return }
        let removedAnchor = camera.syncAnchors.first { $0.id == id }
        camera.syncAnchors.removeAll { $0.id == id }
        media.camera = camera
        project.setMedia(media, for: sourceID)
        do {
            try editorStore.replaceProject(with: project, actionName: "删除摄像头同步点")
            if selectedCameraSyncAnchorID == id { selectedCameraSyncAnchorID = nil }
            if let sourceTime = removedAnchor?.sourceTime,
               let outputTime = cameraSyncOutputTime(forSourceTime: sourceTime) {
                playbackController.scheduleCameraSyncAudition(at: outputTime)
            }
        } catch {
            onError(error.localizedDescription)
        }
    }

    func cameraSyncOutputTime(forSourceTime time: TimeInterval, inSegment segmentID: UUID? = nil) -> TimeInterval? {
        guard let sourceID = cameraSyncSourceID, let timelineMap else { return nil }
        if let segmentID, let time = timelineMap.outputTime(forSourceTime: time, inSegment: segmentID) { return time }
        return timelineMap.outputPositions(forSourceTime: time, sourceID: sourceID)
            .min { abs($0.time - playbackTime) < abs($1.time - playbackTime) }?.time
    }

    func presentedCameraSyncAnchor(id: UUID) -> MediaSyncAnchor? {
        if cameraSyncAnchorDrag?.original.id == id { return cameraSyncAnchorDrag?.draft }
        return cameraSyncAnchors.first(where: { $0.id == id })
    }

    var cameraSyncDisplayRange: TimeInterval {
        derivedPresentationCache.cameraSyncDisplayRange(
            for: cameraSyncAnchors
        )
    }

    func cameraSyncY(
        offset: TimeInterval,
        displayRange: TimeInterval
    ) -> CGFloat {
        // Scale with the lane (62 pt at scale 1, centre 41, swing 14).
        let centerY: CGFloat = cameraSyncTimelineHeight * 41 / 62
        let amplitude: CGFloat = cameraSyncTimelineHeight * 14 / 62
        let normalized = min(max(offset / max(displayRange, 0.001), -1), 1)
        return centerY - CGFloat(normalized) * amplitude
    }

    func cameraSyncOffsetLabel(_ offset: TimeInterval) -> String {
        String(format: "%+d ms", Int((offset * 1_000).rounded()))
    }
}

extension EditorTimelineView {
    // SYNC-003: camera drift is authored against the original screen clock,
    // but presented on the ripple-edited output clock. This keeps markers at
    // the same recorded moment after cuts while making the correction visible
    // exactly where the editor will hear and see it.
    func cameraSyncTimeline(width: CGFloat, duration: TimeInterval) -> some View {
        let displayRange = cameraSyncDisplayRange
        return ZStack(alignment: .topLeading) {
            timelineLaneSurface(
                isFocused: focusedTimelineLane == .cameraSync
            )
            Color.clear
                .contentShape(Rectangle())
                .gesture(
                    SpatialTapGesture(
                        count: 2,
                        coordinateSpace: .named(editorTimelineDocumentCoordinateSpace)
                    )
                        .onEnded { event in
                            addCameraSyncAnchor(
                                atDocumentX: event.location.x,
                                width: width,
                                duration: duration
                            )
                        }
                        .exclusively(before:
                            SpatialTapGesture(
                                coordinateSpace: .named(editorTimelineDocumentCoordinateSpace)
                            )
                            .onEnded { _ in
                                dismissCameraSyncSelection()
                                clearTimelineSelection()
                            }
                        )
                )

            Path { path in
                let baselineY = cameraSyncY(offset: 0, displayRange: displayRange)
                path.move(to: CGPoint(x: 0, y: baselineY))
                path.addLine(to: CGPoint(x: width, y: baselineY))
            }
            .stroke(
                EditorConsole.Track.cameraSync.stroke.opacity(0.30),
                style: StrokeStyle(lineWidth: 1, dash: [4, 4])
            )
            .allowsHitTesting(false)

            cameraSyncCurvePath(
                width: width,
                duration: duration,
                displayRange: displayRange
            )
            .stroke(EditorConsole.Track.cameraSync.stroke, style: StrokeStyle(lineWidth: 2, lineJoin: .round))
            .allowsHitTesting(false)

            Text(String(format: appLocalized("基准 %@"), cameraSyncOffsetLabel(cameraSyncBaselineOffset)))
                .font(.appUI(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(EditorConsole.Track.cameraSync.text)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(EditorTheme.panelRaised.opacity(0.92), in: Capsule())
                .offset(x: 7, y: 5)
                .allowsHitTesting(false)

            if cameraSyncAnchors.isEmpty {
                Text("双击添加同步点 · 单击空白取消选中")
                    .font(.appUI(size: 10))
                    .foregroundStyle(.secondary.opacity(0.8))
                    .offset(x: 104, y: 8)
                    .allowsHitTesting(false)
            }

            let visibleRange = clampedTimelineVisibleDocumentRange(width: width)
            let anchorViewport = (visibleRange.lowerBound - 80)...(visibleRange.upperBound + 80)
            ForEach(cameraSyncAnchors) { persistedAnchor in
                let anchor = cameraSyncAnchorDrag?.original.id == persistedAnchor.id
                    ? cameraSyncAnchorDrag?.draft ?? persistedAnchor
                    : persistedAnchor
                let isSelected = selectedCameraSyncAnchorID == anchor.id
                if let sourceID = cameraSyncSourceID {
                    ForEach(timelineMap?.outputPositions(forSourceTime: anchor.sourceTime, sourceID: sourceID) ?? []) { occurrence in
                        let x = CGFloat(occurrence.time / max(duration, 0.001)) * width
                        if isSelected || anchorViewport.contains(x) {
                            let y = cameraSyncY(offset: anchor.offset, displayRange: displayRange)
                            cameraSyncAnchorMarker(anchor: anchor, occurrenceID: occurrence.segmentID,
                                x: x, y: y, width: width, duration: duration)
                        }
                    }
                }
            }

            if let selectedCameraSyncAnchorID,
               let anchor = presentedCameraSyncAnchor(id: selectedCameraSyncAnchorID),
               let outputTime = cameraSyncOutputTime(forSourceTime: anchor.sourceTime) {
                let x = CGFloat(outputTime / max(duration, 0.001)) * width
                cameraSyncAnchorControls(anchor: anchor)
                    .offset(
                        x: min(max(x + 15, 98), max(width - 188, 98)),
                        y: 3
                    )
            }
        }
        .frame(width: width, height: cameraSyncTimelineHeight, alignment: .topLeading)
        .help("双击空白处添加同步点；单击空白取消选中；调整后自动试听并返回")
    }

    func cameraSyncCurvePath(
        width: CGFloat,
        duration: TimeInterval,
        displayRange: TimeInterval
    ) -> Path {
        var path = Path()
        guard let timelineMap else { return path }
        let samples = derivedPresentationCache.cameraSyncPathSamples(
            map: timelineMap,
            sourceID: cameraSyncSourceID,
            anchors: cameraSyncAnchors
        )
        for sample in samples {
            let point = CGPoint(
                x: CGFloat(sample.outputTime / max(duration, 0.001)) * width,
                y: cameraSyncY(
                    offset: sample.offset,
                    displayRange: displayRange
                )
            )
            if sample.startsSubpath {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        return path
    }

    func cameraSyncAnchorMarker(
        anchor: MediaSyncAnchor,
        occurrenceID: UUID,
        x: CGFloat,
        y: CGFloat,
        width: CGFloat,
        duration: TimeInterval
    ) -> some View {
        let isSelected = selectedCameraSyncAnchorID == anchor.id
        return Group {
            if !isSelected {
                Text(cameraSyncOffsetLabel(cameraSyncBaselineOffset + anchor.offset))
                    .font(.appUI(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(EditorConsole.Track.cameraSync.text)
                    .frame(width: 70)
                    .offset(x: min(max(x - 35, 0), max(width - 70, 0)), y: 3)
                    .allowsHitTesting(false)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(isSelected ? Color.white : editorCameraSyncClip)
                    .overlay {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .stroke(EditorConsole.Track.cameraSync.stroke, lineWidth: isSelected ? 2 : 1)
                    }
                    .frame(width: 11, height: 11)
                    .rotationEffect(.degrees(45))
                    .shadow(color: Color.black.opacity(0.45), radius: 2, y: 1)
            }
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
                .offset(x: x - 14, y: y - 14)
                .gesture(cameraSyncAnchorGesture(
                    anchor: anchor,
                    occurrenceID: occurrenceID,
                    width: width,
                    duration: duration
                ))
                .contextMenu {
                    Button("画面延后 \(cameraSyncAdjustmentStepMilliseconds)ms") {
                        nudgeCameraSyncAnchor(id: anchor.id, by: -cameraSyncAdjustmentStep)
                    }
                    Button("画面提前 \(cameraSyncAdjustmentStepMilliseconds)ms") {
                        nudgeCameraSyncAnchor(id: anchor.id, by: cameraSyncAdjustmentStep)
                    }
                    Divider()
                    Button("删除同步点", role: .destructive) {
                        removeCameraSyncAnchor(id: anchor.id)
                    }
                }
                .accessibilityLabel("摄像头同步点")
                .accessibilityValue(cameraSyncOffsetLabel(cameraSyncBaselineOffset + anchor.offset))
        }
    }

    func cameraSyncAnchorControls(anchor: MediaSyncAnchor) -> some View {
        HStack(spacing: 3) {
            Text(cameraSyncOffsetLabel(cameraSyncBaselineOffset + anchor.offset))
                .font(.appUI(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(EditorConsole.Track.cameraSync.text)
            Button { nudgeCameraSyncAnchor(id: anchor.id, by: -cameraSyncAdjustmentStep) } label: {
                Text("延\(cameraSyncAdjustmentStepMilliseconds)")
                    .font(.appUI(size: 10, weight: .semibold))
            }
            .buttonStyle(.editorQuiet)
            .help("画面延后 \(cameraSyncAdjustmentStepMilliseconds)ms，并自动试听")
            Button { nudgeCameraSyncAnchor(id: anchor.id, by: cameraSyncAdjustmentStep) } label: {
                Text("提\(cameraSyncAdjustmentStepMilliseconds)")
                    .font(.appUI(size: 10, weight: .semibold))
            }
            .buttonStyle(.editorQuiet)
            .help("画面提前 \(cameraSyncAdjustmentStepMilliseconds)ms，并自动试听")
            Button(role: .destructive) { removeCameraSyncAnchor(id: anchor.id) } label: {
                AppLineIcon(kind: .trash, size: 16)
            }
            .buttonStyle(.editorDestructiveIcon)
            .help("删除同步点")
        }
        .padding(.horizontal, 6)
        .frame(height: 34)
        .background(
            Color.black.opacity(0.84),
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(editorCameraSyncClip.opacity(0.45), lineWidth: 0.75)
        }
    }

    func cameraSyncAnchorGesture(
        anchor: MediaSyncAnchor,
        occurrenceID: UUID,
        width: CGFloat,
        duration: TimeInterval
    ) -> some Gesture {
        DragGesture(
            minimumDistance: 0,
            coordinateSpace: .named(editorTimelineDocumentCoordinateSpace)
        )
        .onChanged { value in
                EditorDragFrameCoalescer.shared.submit {
            selectedCameraSyncAnchorID = anchor.id
            let origin = cameraSyncAnchorDrag?.original.id == anchor.id
                ? cameraSyncAnchorDrag?.original ?? anchor
                : anchor
            guard let sourceTime = cameraSyncSourceTime(
                atDocumentX: value.location.x,
                width: width,
                duration: duration
            ) else { return }
            var draft = origin
            draft.sourceTime = sourceTime
            draft.offset = min(max(
                origin.offset - TimeInterval(value.translation.height) * 0.010,
                -10
            ), 10)
            cameraSyncAnchorDrag = CameraSyncAnchorDrag(original: origin, draft: draft)
        }
}
        .onEnded { value in
                EditorDragFrameCoalescer.shared.flush()
            defer { cameraSyncAnchorDrag = nil }
            guard hypot(value.translation.width, value.translation.height) >= 2,
                  let draft = cameraSyncAnchorDrag?.draft else {
                if let outputTime = cameraSyncOutputTime(forSourceTime: anchor.sourceTime, inSegment: occurrenceID) {
                    seekTimeline(to: outputTime)
                }
                return
            }
            if replaceCameraSyncAnchor(draft, actionName: "调整摄像头同步点"),
               let outputTime = cameraSyncOutputTime(forSourceTime: draft.sourceTime, inSegment: occurrenceID) {
                playbackController.scheduleCameraSyncAudition(at: outputTime)
            }
        }
    }

    func addCameraSyncAnchor(
        atDocumentX x: CGFloat,
        width: CGFloat,
        duration: TimeInterval
    ) {
        guard let sourceTime = cameraSyncSourceTime(
            atDocumentX: x,
            width: width,
            duration: duration
        ) else { return }
        let anchor = MediaSyncAnchor(
            sourceTime: sourceTime,
            offset: derivedPresentationCache.cameraSyncCurve(
                for: cameraSyncAnchors
            ).offset(atSourceTime: sourceTime)
        )
        let didInsert = replaceCameraSyncAnchor(anchor, actionName: "添加摄像头同步点")
        selectedCameraSyncAnchorID = anchor.id
        if let outputTime = cameraSyncOutputTime(forSourceTime: sourceTime) {
            if didInsert {
                    playbackController.scheduleCameraSyncAudition(at: outputTime)
            } else {
                seekTimeline(to: outputTime)
            }
        }
    }

    func cameraSyncSourceTime(
        atDocumentX x: CGFloat,
        width: CGFloat,
        duration: TimeInterval
    ) -> TimeInterval? {
        guard width > 0, duration > 0, let timelineMap else { return nil }
        let outputTime = min(
            max(TimeInterval(x / width) * duration, 0),
            max(duration - 0.000_001, 0)
        )
        guard let position = timelineMap.sourcePosition(atOutputTime: outputTime),
              position.sourceID == cameraSyncSourceID else { return nil }
        return position.time
    }

    func replaceCameraSyncAnchor(
        _ anchor: MediaSyncAnchor,
        actionName: String
    ) -> Bool {
        var project = editorStore.project
        guard let sourceID = cameraSyncSourceID, var media = project.source(sourceID)?.media, var camera = media.camera else { return false }
        if let index = camera.syncAnchors.firstIndex(where: { $0.id == anchor.id }) {
            camera.syncAnchors[index] = anchor
        } else {
            camera.syncAnchors.append(anchor)
        }
        media.camera = camera
        project.setMedia(media, for: sourceID)
        do {
            try editorStore.replaceProject(with: project, actionName: actionName)
            return true
        } catch {
            onError(error.localizedDescription)
            return false
        }
    }

    func nudgeCameraSyncAnchor(id: UUID, by delta: TimeInterval) {
        guard var anchor = cameraSyncAnchors.first(where: { $0.id == id }) else { return }
        anchor.offset = min(max(anchor.offset + delta, -10), 10)
        selectedCameraSyncAnchorID = id
        if replaceCameraSyncAnchor(anchor, actionName: "微调摄像头同步点"),
           let outputTime = cameraSyncOutputTime(forSourceTime: anchor.sourceTime) {
            playbackController.scheduleCameraSyncAudition(at: outputTime)
        }
    }
}
