import RecorderCore
import SwiftUI

enum EditorOverlayTimingEditing {
    static func adjustedTiming(
        original: OverlayTiming,
        mode: EditorMotionTimelineEditMode,
        delta: TimeInterval,
        timelineDuration: TimeInterval,
        minimumLeadingStartTime: TimeInterval = 0,
        maximumTrailingEndTime: TimeInterval = .infinity
    ) -> OverlayTiming {
        guard delta.isFinite, timelineDuration.isFinite, timelineDuration > 0 else {
            return original
        }
        let minimumDuration = min(0.08, original.duration)
        var timing = original
        switch mode {
        case .move:
            timing.startTime = min(
                max(original.startTime + delta, 0),
                max(timelineDuration - original.duration, 0)
            )
        case .leading:
            let end = min(max(original.endTime, minimumDuration), timelineDuration)
            let lowerBound = min(
                max(minimumLeadingStartTime, 0),
                end - minimumDuration
            )
            timing.startTime = min(
                max(original.startTime + delta, lowerBound),
                end - minimumDuration
            )
            timing.duration = end - timing.startTime
        case .trailing:
            let end = min(
                max(original.endTime + delta, original.startTime + minimumDuration),
                min(timelineDuration, maximumTrailingEndTime)
            )
            timing.duration = end - original.startTime
        }
        return timing
    }

}

extension EditorTimelineView {
    /// EDT-061: built once per change of the added-material clips and shared
    /// by every lane, label and height lookup in a render (previously each
    /// lookup rebuilt and re-sorted every clip, hundreds of times per frame).
    var overlayTimelineClips: [TimelineOverlayClip] {
        derivedPresentationCache.overlayClips(for: editorStore, reordering: primaryReorderPreviewTimeline)
    }

    func laneRows(_ lane: TimelineLane) -> [EditorTimelineOverlayRow] {
        derivedPresentationCache.laneRows(lane, for: editorStore, reordering: primaryReorderPreviewTimeline)
    }
}

extension EditorTimelineDerivedPresentationCache {
    func buildOverlayTimelineClips(from timeline: ProjectTimeline, in base: RecorderProject) -> [TimelineOverlayClip] {
        let names = EditorClipNames(timeline.mediaAssets)
        let effects = timeline.screenEffectClips.map {
            TimelineOverlayClip(id: $0.id, timing: $0.timing, title: $0.displayName,
                                kind: .screenEffect, layerIndex: -3)
        }
        let mosaics = timeline.mosaicClips.map {
            TimelineOverlayClip(
                id: $0.id,
                timing: $0.timing,
                title: appLocalized($0.style == .spotlight ? "突出" : "柔化"),
                kind: .mosaic,
                layerIndex: -1
            )
        }
        let orderedStickers = timeline.stickerClips
            .sorted {
                $0.layerIndex == $1.layerIndex
                    ? $0.id.uuidString < $1.id.uuidString
                    : $0.layerIndex < $1.layerIndex
            }
        let stickers = orderedStickers.enumerated().map { rank, sticker in
            TimelineOverlayClip(
                id: sticker.id,
                timing: sticker.timing,
                title: sticker.titleCard?.text ?? sticker.annotationTitle ?? names.image(sticker.relativePath, fallback: orderedStickers.count > 1
                    ? String(format: appLocalized("贴图 · 层 %lld"), Int64(rank + 1))
                    : appLocalized("贴图")),
                kind: .sticker,
                layerIndex: sticker.layerIndex,
                sourcePath: sticker.relativePath,
                sourceStart: sticker.sourceStart,
                playbackRate: sticker.playbackRate,
                layer: sticker.layerIndex,
                isTitle: sticker.titleCard != nil
            )
        }
        let motionNames = HTMLMotionEditing.DisplayNames(assets: timeline.mediaAssets)
        let animations = timeline.animationClips.map {
            TimelineOverlayClip(
                id: $0.id,
                timing: $0.timing,
                title: $0.titleSceneLabel ?? motionNames.name(for: $0.sourcePath),
                kind: .animation,
                layerIndex: 10_000 + $0.layerIndex,
                layer: $0.layerIndex,
                isTitle: $0.titleSceneID != nil
            )
        }
        let audio = timeline.audioClips.map {
            TimelineOverlayClip(
                id: $0.id,
                timing: $0.timing,
                title: names.audio($0),
                kind: .audio,
                layerIndex: 20_000,
                sourcePath: $0.sourcePath,
                sourceStart: $0.sourceStart,
                playbackRate: $0.playbackRate,
                isEffect: $0.kind == .effect, isVoiceover: $0.kind == .voiceover,
                audioLane: $0.lane,
                isMuted: $0.isMuted
            )
        }
        let subtitles = timeline.subtitleCues.map {
            TimelineOverlayClip(
                id: $0.id,
                timing: $0.timing,
                title: $0.text,
                kind: .subtitle,
                layerIndex: 30_000
            )
        }
        let videos = timeline.videoClips.map {
            TimelineOverlayClip(
                id: $0.id,
                timing: $0.timing,
                title: names.video($0, in: base),
                kind: .video,
                layerIndex: -2,
                sourcePath: $0.sourcePath,
                sourceStart: $0.sourceStart,
                playbackRate: $0.playbackRate,
                layer: $0.layerIndex
            )
        }
        return (effects + videos + mosaics + stickers + animations + audio + subtitles).sorted {
            if $0.timing.startTime != $1.timing.startTime {
                return $0.timing.startTime < $1.timing.startTime
            }
            if $0.layerIndex != $1.layerIndex {
                return $0.layerIndex < $1.layerIndex
            }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    /// Simultaneous clips get their own row, non-overlapping clips share one.
    func packLaneRows(_ lane: TimelineLane, clips: [TimelineOverlayClip]) -> [[TimelineOverlayClip]] {
        var rows: [[TimelineOverlayClip]] = []
        var rowEnds: [TimeInterval] = []
        for clip in clips where lane.contains(clip) {
            // Touching edges share a row; a few milliseconds of float drift
            // after snapping must not push a clip onto a second row.
            if let row = rowEnds.firstIndex(where: { $0 <= clip.timing.startTime + 0.005 }) {
                rows[row].append(clip)
                rowEnds[row] = clip.timing.endTime
            } else {
                rows.append([clip])
                rowEnds.append(clip.timing.endTime)
            }
        }
        return rows
    }
}

extension EditorTimelineView {
    func baseRowPitch(for lane: TimelineLane) -> CGFloat {
        TimelineRowMetrics.pitch(for: lane, contents: laneSummary.contents[lane] ?? [])
    }

    func baseLaneHeight(_ lane: TimelineLane) -> CGFloat {
        let count = lane.holdsClips ? max(laneRows(lane).count, 1) : 1
        return CGFloat(count) * baseRowPitch(for: lane)
    }

    func laneHeight(_ lane: TimelineLane) -> CGFloat { baseLaneHeight(lane) * trackScale }
    func rowPitch(for lane: TimelineLane) -> CGFloat { baseRowPitch(for: lane) * trackScale }
    func rowInset(for lane: TimelineLane) -> CGFloat { TimelineRowMetrics.inset(for: rowPitch(for: lane)) }

    // MARK: Groups (画面叠加 / 画面效果)

    /// Expanded, a group shows at most three layers; the rest fold into a
    /// "还有 N 层 · 展开" row.
    static var maximumVisibleOverlayLayers: Int { 3 }

    var collapsedLaneGroups: Set<String> {
        Set(collapsedTimelineGroupsRaw.split(separator: ",").map(String.init))
    }

    func isLaneGroupCollapsed(_ group: TimelinePostLane) -> Bool {
        collapsedLaneGroups.contains(group.rawValue)
    }

    func toggleLaneGroup(_ group: TimelinePostLane) {
        toggleTrackGroup(key: group.rawValue)
    }

    func toggleTrackGroup(key: String) {
        cancelActiveTimelineGesture()
        var groups = collapsedLaneGroups
        if !groups.insert(key).inserted { groups.remove(key) }
        withAnimation(.timingCurve(0.2, 0, 0, 1, duration: 0.24)) {
            collapsedTimelineGroupsRaw = groups.sorted().joined(separator: ",")
            if key == TimelinePostLane.layers.rawValue { showsAllOverlayLayers = false }
        }
    }

    /// Clips a group's collapsed row draws as occupancy bands.
    func laneGroupClips(_ group: TimelinePostLane) -> [TimelineOverlayClip] {
        let hidden = derivedPresentationCache.hiddenPostLanes(hiddenPostLanesRaw)
        return overlayTimelineClips.filter { clip in
            let lane = clip.lane
            return lane.group == group && !hidden.contains(lane.visibilityGroup.visibilityKey)
        }
    }

    /// Part of the timeline layout key: anything that changes lane rows.
    var laneGroupLayoutKey: String {
        collapsedTimelineGroupsRaw + (showsAllOverlayLayers ? "|all" : "")
    }

    func isPostLaneHidden(_ group: TimelinePostLane) -> Bool {
        group == .effects ? !showsOverlayTimeline
            : derivedPresentationCache.hiddenPostLanes(hiddenPostLanesRaw).contains(group.visibilityKey)
    }

    func setPostLane(_ group: TimelinePostLane, visible: Bool) {
        var hidden = derivedPresentationCache.hiddenPostLanes(hiddenPostLanesRaw)
        if visible { hidden.remove(group.visibilityKey) } else { hidden.insert(group.visibilityKey) }
        withAnimation(SpringMotion.settle) { hiddenPostLanesRaw = hidden.sorted().joined(separator: ",") }
    }

    func postLaneClipCount(_ group: TimelinePostLane) -> Int {
        laneSummary.counts[group] ?? 0
    }

    var laneSummary: EditorTimelineDerivedPresentationCache.LaneSummary {
        derivedPresentationCache.laneSummary(for: overlayTimelineClips)
    }

    /// Visual layers from top (front) to bottom (back).
    var visualLayers: [Int] { laneSummary.visualLayers }

    var draggingSound: Bool { timelineMediaDragActive && recordingDropPreview.item?.kind == .audio }
    var draggingVisual: Bool {
        timelineMediaDragActive && !draggingSound && recordingDropPreview.item?.isMovement != true
    }

    var audioLanes: [Int] {
        var lanes = laneSummary.audioLanes
        if let lane = playbackController.voiceover.recordingLane, !lanes.contains(lane) {
            lanes.append(lane)
            lanes.sort()
        }
        guard draggingSound else { return lanes }
        return lanes + [AudioDropPlacement.newLane(after: lanes, locks: editorStore.trackLocks.tracks)]
    }

    /// Keep captions next to the recording. An expanded group shares its
    /// disclosure with its first row; a folded one occupies a single band.
    var upperLanes: [TimelineLane] {
        var lanes: [TimelineLane] = []
        let titles = draggingVisual || !isPostLaneHidden(.titles)
        let pictures = draggingVisual || !isPostLaneHidden(.layers)
        let summary = laneSummary
        let visible = summary.layers(showTitles: titles, showPictures: pictures)
        let layers = visible.isEmpty && draggingVisual ? [0] : visible
        if !layers.isEmpty {
            if isLaneGroupCollapsed(.layers) && !draggingVisual {
                lanes.append(.groupHeader(.layers))
            } else {
                // Count actual compositing layers for disclosure, including
                // both companion rows of the last visible layer.
                let limit = showsAllOverlayLayers ? layers.count : Self.maximumVisibleOverlayLayers
                for layer in layers.prefix(limit) {
                    if titles && summary.contents[.titles(layer)] != nil { lanes.append(.titles(layer)) }
                    if pictures && (summary.contents[.layer(layer)] != nil || visible.isEmpty) {
                        lanes.append(.layer(layer))
                    }
                }
                if layers.count > limit { lanes.append(.moreLayers(layers.count - limit)) }
            }
        }
        if !isPostLaneHidden(.subtitles) && postLaneClipCount(.subtitles) > 0 { lanes.append(.subtitles) }
        return lanes
    }

    /// Below the motion tracks, show just the affected rows, then audio.
    var lowerLanes: [TimelineLane] {
        var lanes: [TimelineLane] = []
        if hasEffectsLane && !motionGroupFolded {
            if isLaneGroupCollapsed(.effects) {
                lanes.append(.groupHeader(.effects))
            } else {
                if laneSummary.contents[.screenEffects] != nil { lanes.append(.screenEffects) }
                if laneSummary.contents[.effects] != nil { lanes.append(.effects) }
            }
        }
        let previewingAudio = draggingSound || playbackController.voiceover.recordingLane != nil
        if previewingAudio || !isPostLaneHidden(.audio), !audioLanes.isEmpty {
            if isLaneGroupCollapsed(.audio) && !previewingAudio { lanes.append(.groupHeader(.audio)) }
            else { lanes += audioLanes.map(TimelineLane.audio) }
        }
        return lanes
    }

    var postLanesHeight: CGFloat { (upperLanes + lowerLanes).reduce(0) { $0 + laneHeight($1) } }

    /// Where the recording lane begins (below the ruler and upper lanes).
    var primaryLaneTop: CGFloat {
        timelineRulerHeight + upperLanes.reduce(0) { $0 + laneHeight($1) }
    }

    /// A visual layer keeps its name as clips change. Its glyph can still reflect the contents.
    func laneTitle(_ lane: TimelineLane) -> String {
        switch lane {
        case .subtitles: return "字幕"
        case .screenEffects: return "画面效果"
        case .effects: return "柔化与突出"
        case let .groupHeader(group): return group.title
        case .moreLayers: return "画面叠加"
        case .titles: return "标题"
        case .layer: return "叠加"
        case let .audio(index):
            if playbackController.voiceover.recordingLane == index { return "旁白" }
            if laneSummary.voiceoverLanes.contains(index) {
                return laneSummary.otherAudioLanes.contains(index) ? "音频" : "旁白"
            }
            let kinds = laneSummary.contents[lane]
            if kinds == nil && draggingSound { return "音频" }
            if kinds?.count ?? 0 > 1 { return "音频" }
            return kinds?.contains(.soundEffect) == true ? "音效" : "音乐"
        }
    }

    func laneHue(_ lane: TimelineLane) -> EditorTimelineHue {
        guard let kinds = laneSummary.contents[lane], kinds.count == 1,
              let first = kinds.first else { return .forLane(lane) }
        return first
    }

    /// Document y of a lane's top edge.
    func laneTop(_ lane: TimelineLane) -> CGFloat {
        if let i = upperLanes.firstIndex(of: lane) {
            return timelineRulerHeight + upperLanes[..<i].reduce(0) { $0 + laneHeight($1) }
        }
        if let i = lowerLanes.firstIndex(of: lane) {
            let lowerStart = timelineCanvasHeight - lowerLanes.reduce(0) { $0 + laneHeight($1) }
            return lowerStart + lowerLanes[..<i].reduce(0) { $0 + laneHeight($1) }
        }
        return 0
    }

    func lane(of clip: TimelineOverlayClip) -> TimelineLane? {
        clip.lane
    }

    /// Where a clip moved vertically to document y would land: an existing
    /// compatible track, or a new one above/below the stack.
    func laneDropTarget(for clip: TimelineOverlayClip, atY y: CGFloat) -> EditorDropLane? {
        switch clip.kind {
        case .video, .sticker, .animation:
            if y >= primaryLaneTop, y < primaryLaneTop + primaryTimelineHeight {
                return canMoveVisualToMain(clip.id) && overlayGroupOriginals.isEmpty ? .mainTrack : nil
            }
            guard y < primaryLaneTop else { return nil }
            let layers = upperLanes.filter { $0.visualLayer != nil }
            guard let first = layers.first else { return nil }
            if y < laneTop(first) { return .newLayer }
            for lane in layers where y >= laneTop(lane) && y < laneTop(lane) + laneHeight(lane) {
                if let n = lane.visualLayer { return .layer(n) }
            }
            return .newLayerBelow
        case .audio:
            let lanes = lowerLanes.filter { if case .audio = $0 { true } else { false } }
            guard let first = lanes.first, let last = lanes.last else { return nil }
            if y < laneTop(first) { if case let .audio(n) = first { return .audio(n) } }
            for lane in lanes where y >= laneTop(lane) && y < laneTop(lane) + laneHeight(lane) {
                if case let .audio(n) = lane { return .audio(n) }
            }
            return y >= laneTop(last) + laneHeight(last) ? .newAudio : nil
        default:
            return nil
        }
    }

    /// Row centre of a clip inside its lane, in document coordinates.
    func clipCenterY(_ clip: TimelineOverlayClip) -> CGFloat? {
        guard let lane = lane(of: clip),
              let row = laneRows(lane).firstIndex(where: { $0.includes(clip.kind.selection(id: clip.id)) })
        else { return nil }
        return laneTop(lane) + (CGFloat(row) + 0.5) * rowPitch(for: lane)
    }

    /// Swaps a whole layer with the next one above (+1) or below (-1).
    func moveLayer(_ layer: Int, toward direction: Int) {
        let order = visualLayers.sorted()
        guard let index = order.firstIndex(of: layer), order.indices.contains(index + direction) else { return }
        let other = order[index + direction]
        commitTimelineEdit(editorStore, action: "调整层级") { timeline in
            func swap(_ value: Int) -> Int { value == layer ? other : value == other ? layer : value }
            for i in timeline.stickerClips.indices { timeline.stickerClips[i].layerIndex = swap(timeline.stickerClips[i].layerIndex) }
            for i in timeline.animationClips.indices { timeline.animationClips[i].layerIndex = swap(timeline.animationClips[i].layerIndex) }
            for i in timeline.videoClips.indices { timeline.videoClips[i].layerIndex = swap(timeline.videoClips[i].layerIndex) }
        }
    }

    enum LayerMove { case front, forward, backward, back }

    /// Moves one clip onto its own layer in front of / behind its neighbours.
    func moveClip(_ clip: TimelineOverlayClip, _ move: LayerMove) {
        let order = visualLayers.sorted()
        let target: Int
        switch move {
        case .front: target = (order.last ?? 0) * 2 + 1
        case .back: target = (order.first ?? 0) * 2 - 1
        case .forward: target = (order.first { $0 > clip.layer } ?? clip.layer) * 2 + 1
        case .backward: target = (order.last { $0 < clip.layer } ?? clip.layer) * 2 - 1
        }
        commitTimelineEdit(editorStore, action: "调整层级") { timeline in
            for i in timeline.stickerClips.indices { timeline.stickerClips[i].layerIndex *= 2 }
            for i in timeline.animationClips.indices { timeline.animationClips[i].layerIndex *= 2 }
            for i in timeline.videoClips.indices { timeline.videoClips[i].layerIndex *= 2 }
            switch clip.kind {
            case .sticker: if let i = timeline.stickerClips.firstIndex(where: { $0.id == clip.id }) { timeline.stickerClips[i].layerIndex = target }
            case .animation: if let i = timeline.animationClips.firstIndex(where: { $0.id == clip.id }) { timeline.animationClips[i].layerIndex = target }
            case .video: if let i = timeline.videoClips.firstIndex(where: { $0.id == clip.id }) { timeline.videoClips[i].layerIndex = target }
            default: break
            }
            timeline.compactVisualLayers()
        }
    }

    /// Moves an audio clip to another audio row (a new row past the last one).
    func moveAudioClip(_ clip: TimelineOverlayClip, by delta: Int) {
        commitTimelineEdit(editorStore, action: "调整音轨") { timeline in
            guard let i = timeline.audioClips.firstIndex(where: { $0.id == clip.id }) else { return }
            timeline.audioClips[i].lane = max(timeline.audioClips[i].lane + delta, 0)
        }
    }

    func trimScreenEffectClip(id: UUID, edge: RecordingSegmentTrimEdge, atTime time: TimeInterval) {
        var timeline = editorStore.project.timeline
        guard let index = timeline.screenEffectClips.firstIndex(where: { $0.id == id }),
              trimOverlayTiming(&timeline.screenEffectClips[index].timing, edge: edge, atTime: time) else { return }
        replaceOverlayTimeline(timeline, actionName: "修剪画面效果")
    }

    func trimMosaicClip(
        id: UUID,
        edge: RecordingSegmentTrimEdge,
        atTime time: TimeInterval
    ) {
        var timeline = editorStore.project.timeline
        guard let index = timeline.mosaicClips.firstIndex(where: { $0.id == id }) else {
            return
        }
        var clip = timeline.mosaicClips[index]
        guard trimOverlayTiming(&clip.timing, edge: edge, atTime: time) else {
            return
        }
        timeline.mosaicClips[index] = clip
        replaceOverlayTimeline(timeline, actionName: clip.style == .spotlight ? "修剪突出" : "修剪柔化")
    }

    func trimStickerClip(
        id: UUID,
        edge: RecordingSegmentTrimEdge,
        atTime time: TimeInterval
    ) {
        var timeline = editorStore.project.timeline
        guard let index = timeline.stickerClips.firstIndex(where: { $0.id == id }) else {
            return
        }
        var clip = timeline.stickerClips[index]
        let previousStart = clip.timing.startTime
        guard trimOverlayTiming(&clip.timing, edge: edge, atTime: time) else {
            return
        }
        clip.sourceStart += (clip.timing.startTime - previousStart) * clip.playbackRate
        timeline.stickerClips[index] = clip
        replaceOverlayTimeline(timeline, actionName: "修剪贴图")
    }

    private func trimOverlayTiming(
        _ timing: inout OverlayTiming,
        edge: RecordingSegmentTrimEdge,
        atTime time: TimeInterval
    ) -> Bool {
        guard time > timing.startTime + 0.01,
              time < timing.endTime - 0.01 else { return false }
        switch edge {
        case .left:
            let end = timing.endTime
            timing.startTime = time
            timing.duration = end - time
        case .right:
            timing.duration = time - timing.startTime
        }
        return true
    }

    private func replaceOverlayTimeline(
        _ timeline: ProjectTimeline,
        actionName: String
    ) {
        do {
            try editorStore.replaceTimeline(with: timeline, actionName: actionName)
        } catch {
            onError(error.localizedDescription)
        }
    }

    func splitScreenEffectClip(id: UUID, atTime time: TimeInterval) {
        var timeline = editorStore.project.timeline
        guard let i = timeline.screenEffectClips.firstIndex(where: { $0.id == id }),
              timeline.screenEffectClips[i].timing.canSplitOverlay(at: time) else { return }
        var right = timeline.screenEffectClips[i]
        timeline.screenEffectClips[i].timing.duration = time - right.timing.startTime
        right.id = UUID()
        right.timing = OverlayTiming(startTime: time, duration: right.timing.endTime - time)
        timeline.screenEffectClips.insert(right, at: i + 1)
        do {
            try editorStore.replaceTimeline(with: timeline, actionName: "分割画面效果")
            editorStore.selection = .screenEffect(right.id)
            showSplit(at: time, selection: .screenEffect(right.id))
        } catch {
            onError(error.localizedDescription)
        }
    }

    func splitMosaicClip(id: UUID, atTime time: TimeInterval) {
        var timeline = editorStore.project.timeline
        guard let index = timeline.mosaicClips.firstIndex(where: { $0.id == id }) else {
            return
        }
        let original = timeline.mosaicClips[index]
        guard original.timing.canSplitOverlay(at: time) else { return }
        var left = original
        left.timing.duration = time - original.timing.startTime
        var right = original
        right.id = UUID()
        right.timing = OverlayTiming(
            startTime: time,
            duration: original.timing.endTime - time
        )
        timeline.mosaicClips.replaceSubrange(index...index, with: [left, right])
        do {
            try editorStore.replaceTimeline(with: timeline, actionName: original.style == .spotlight ? "分割突出" : "分割柔化")
            editorStore.selection = .mosaic(right.id)
            showSplit(at: time, selection: .mosaic(right.id))
        } catch {
            onError(error.localizedDescription)
        }
    }

    func splitStickerClip(id: UUID, atTime time: TimeInterval) {
        var timeline = editorStore.project.timeline
        guard let index = timeline.stickerClips.firstIndex(where: { $0.id == id }) else {
            return
        }
        let original = timeline.stickerClips[index]
        guard original.timing.canSplitOverlay(at: time) else { return }
        var left = original
        left.timing.duration = time - original.timing.startTime
        var right = original
        right.id = UUID()
        right.timing = OverlayTiming(
            startTime: time,
            duration: original.timing.endTime - time
        )
        right.sourceStart += left.timing.duration * original.playbackRate
        timeline.stickerClips.replaceSubrange(index...index, with: [left, right])
        do {
            try editorStore.replaceTimeline(with: timeline, actionName: "分割贴图")
            editorStore.selection = .sticker(right.id)
            showSplit(at: time, selection: .sticker(right.id))
        } catch {
            onError(error.localizedDescription)
        }
    }

    func postLaneTimeline(_ lane: TimelineLane, width: CGFloat, duration: TimeInterval) -> some View {
        let rows = laneRows(lane)
        let createRange = lane == .subtitles ? subtitleCreateRange : lane == overlayCreateLane ? overlayCreateRange : nil
        return ZStack(alignment: .topLeading) {
            timelineLaneSurface(isFocused: rows.contains { $0.includes(editorStore.timelineFocus.overlay) })
            switch lane {
            case .screenEffects, .effects:
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(overlayTrackGesture(clips: [], timelineWidth: width, duration: duration, creationLane: lane))
            case .subtitles:
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(subtitleCreateGesture(width: width, duration: duration))
            case .audio:
                Color.clear
                    .frame(width: width, height: laneHeight(lane))
                    .contentShape(Rectangle())
                    .gesture(timelineMarqueeGesture(width: width, duration: duration))
            default:
                // Empty space belongs to the timeline background, which
                // draws the selection marquee.
                EmptyView()
            }

            let clipRowInset = rowInset(for: lane)
            let clipRowHeight = rowPitch(for: lane) - 2 * clipRowInset
            VStack(spacing: 2 * clipRowInset) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, clips in
                    overlayClipRow(clips: clips, width: width, duration: duration, clipRowHeight: clipRowHeight,
                                   rowTop: laneTop(lane) + clipRowInset + CGFloat(index) * rowPitch(for: lane),
                                   creationLane: lane.group == .effects ? lane : nil,
                                   drawsMarqueeOnEmptyDrag: lane.group == .audio)
                }
            }
            .padding(.vertical, clipRowInset)
            if case let .audio(index) = lane, playbackController.voiceover.recordingLane == index, duration > 0 {
                VoiceoverTimelineClip(session: playbackController.voiceover,
                                      window: TimelineLaneWindow(documentWidth: width,
                                          viewport: clampedTimelineVisibleDocumentRange(width: width),
                                          scale: width / duration),
                                      height: clipRowHeight)
                    .offset(y: clipRowInset)
                    .allowsHitTesting(false)
            }
            // Like the zoom and 3D lanes: a "+" over empty space where a
            // click would create a subtitle (or an effect).
            if lane == .subtitles || lane.group == .effects {
                EditorTimelineCreateIndicator(
                    hover: laneHover,
                    ownership: gestureOwnership,
                    suspended: timelineMediaDragActive || cameraSyncAnchorDrag != nil,
                    x: { hover in
                        guard createRange == nil, let point = hover.post[lane] else { return nil }
                        let time = Double(point.x / max(width, 1)) * duration
                        let occupied = rows.joined().contains {
                            time >= $0.timing.startTime - 0.05 && time <= $0.timing.endTime + 0.05
                        }
                        return occupied ? nil : point.x
                    },
                    fill: EditorTimelineHue.forLane(lane).solid,
                    ink: .white,
                    size: 18
                )
                .frame(height: laneHeight(lane))
            }
            if let range = createRange, range.upperBound - range.lowerBound > 0.01 {
                TimelineRangePreview(hue: .forLane(lane))
                    .frame(width: max(CGFloat((range.upperBound - range.lowerBound) / duration) * width, 3), height: clipRowHeight)
                    .offset(x: CGFloat(range.lowerBound / duration) * width, y: clipRowInset)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: width, height: laneHeight(lane), alignment: .topLeading)
        .onContinuousHover(coordinateSpace: .local) { phase in
            guard lane == .subtitles || lane.group == .effects else { return }
            switch phase {
            case let .active(location): laneHover.post[lane] = location
            case .ended: laneHover.post[lane] = nil
            }
        }
        .overlay { laneDropHighlight(lane) }
        .zIndex(overlayTimelineDrag.map { drag in rows.contains { $0.contains { $0.id == drag.id } } } == true ? 5 : 0)

    }

    /// Shows where a dragged clip or library item will land.
    @ViewBuilder
    func laneDropHighlight(_ lane: TimelineLane) -> some View {
        let hue = EditorTimelineHue.forLane(lane)
        let layers = upperLanes.filter { $0.visualLayer != nil }
        let audio = lowerLanes.filter { if case .audio = $0 { true } else { false } }
        ZStack(alignment: .top) {
            if mediaDropLane == lane || highlightsVisualDrop(on: lane)
                || overlayDragTarget == .audio(audioNumber(lane) ?? .min) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(hue.solid.opacity(0.08))
                    .padding(1)
                if mediaDropLane == lane {
                    TimelineLaneDropIndicator(preview: recordingDropPreview, lane: lane,
                                              viewport: clampedTimelineVisibleDocumentRange(width: timelineContentWidth))
                }
            }
            if overlayDragTarget == .newLayer, lane == layers.first {
                insertionLine(hue.solid, label: "新建轨道").frame(maxHeight: .infinity, alignment: .top)
            }
            if overlayDragTarget == .newLayerBelow, lane == layers.last {
                insertionLine(hue.solid, label: "新建轨道").frame(maxHeight: .infinity, alignment: .bottom)
            }
            if overlayDragTarget == .newAudio, lane == audio.last {
                insertionLine(hue.solid, label: "新建音轨").frame(maxHeight: .infinity, alignment: .bottom)
            }
        }
        .allowsHitTesting(false)
    }

    private func highlightsVisualDrop(on lane: TimelineLane) -> Bool {
        guard case let .layer(layer) = overlayDragTarget, lane.visualLayer == layer else { return false }
        let timeline = editorStore.project.timeline
        let title = overlayTimelineDrag.map { drag in
            switch drag.kind {
            case .sticker: timeline.stickerClips.first { $0.id == drag.id }?.titleCard != nil
            case .animation: timeline.animationClips.first { $0.id == drag.id }?.titleSceneID != nil
            default: false
            }
        } ?? false
        return lane == laneSummary.destinationRow(layer: layer, title: title)
    }

    private func audioNumber(_ lane: TimelineLane) -> Int? { if case let .audio(n) = lane { n } else { nil } }

    private func insertionLine(_ color: Color, label: String) -> some View {
        HStack(spacing: 6) {
            Text(appLocalized(label))
                .font(.appUI(size: 10, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .frame(height: 16)
                .background(Capsule().fill(color))
            Rectangle().fill(color).frame(height: 2)
        }
        .padding(.leading, 4)
    }

    /// Drag across the subtitle lane to add a subtitle for that span (a click
    /// adds two seconds); it never overlaps an existing subtitle.
    func subtitleCreateGesture(width: CGFloat, duration: TimeInterval) -> some Gesture {
        func time(_ x: CGFloat) -> TimeInterval { min(max(Double(x / max(width, 1)) * duration, 0), duration) }
        return DragGesture(minimumDistance: 0)
            .onChanged { value in
                let a = time(value.startLocation.x), b = time(value.location.x)
                subtitleCreateRange = min(a, b)...max(a, b)
            }
            .onEnded { value in
                let range = subtitleCreateRange ?? time(value.startLocation.x)...time(value.startLocation.x)
                subtitleCreateRange = nil
                var start = range.lowerBound
                var end = range.upperBound - range.lowerBound < 0.3 ? start + 2 : range.upperBound
                let cues = editorStore.project.timeline.subtitleCues
                if let previous = cues.last(where: { $0.timing.startTime <= start && $0.timing.endTime > start }) {
                    start = previous.timing.endTime
                }
                if let next = cues.first(where: { $0.timing.startTime > start }) { end = min(end, next.timing.startTime) }
                end = min(end, duration)
                guard end - start > 0.1 else { return }
                let cue = SubtitleCue(timing: OverlayTiming(startTime: start, duration: end - start), text: appLocalized("新字幕"))
                var timeline = editorStore.project.timeline
                timeline.subtitleCues.append(cue)
                timeline.subtitleCues.sort { $0.timing.startTime < $1.timing.startTime }
                do {
                    try editorStore.replaceTimeline(with: timeline, actionName: "添加字幕")
                    editorStore.selection = .subtitle(cue.id)
                } catch {
                    onError(error.localizedDescription)
                }
            }
    }

    /// Right-click anywhere on the timeline: the everyday edits in one place.
    @ViewBuilder
    func timelineContextMenu() -> some View {
        if groupSelectionCount > 1 {
            previewMenu()
            Button(String(format: appLocalized("删除所选（%lld 项）"), Int64(groupSelectionCount)), role: .destructive) {
                removeGroupSelection()
            }
            Divider()
        }
        Button(appLocalized("粘贴")) { pasteTimelineClip(at: clipboardContextTime ?? clipboardInsertionTime) }
            .disabled(!clipClipboard.hasClip)
        Button(appLocalized("在播放头分割")) { splitCurrentTimelineSelectionAtPlayhead() }
            .disabled(!canSplitCurrentTimelineSelectionAtPlayhead)
            .help(String(format: appLocalized(currentTimelineSplitHelp), editorStore.shortcuts[.split].label))
            .accessibilityLabel(appLocalized(currentTimelineSplitAccessibilityLabel))
        Divider()
        Button(appLocalized("在播放头添加字幕")) { editorStore.addSubtitleAtPlayhead() }
        Button(appLocalized("在播放头插入黑场")) { insertBlackAtPlayhead() }
        Button(appLocalized("整理轨道")) {
            commitTimelineEdit(editorStore, action: "整理轨道") { $0.organizeTracks() }
        }
        Divider()
        Button(appLocalized("显示全部轨道")) {
            withAnimation(SpringMotion.settle) {
                visibleTracks.formUnion([.zoom, .screenMotion, .cameraMotion, .overlays])
                hiddenPostLanesRaw = ""
            }
        }
    }

    /// A context command must neither extend a group nor move the playhead.
    private func selectSingleContextClip(_ selection: EditorSelection) {
        multiSelection = []
        selectedPrimarySegmentIDs = []
        selectedCameraSyncAnchorID = nil
        editorStore.selection = selection
    }

    /// Stacking and track moves for a clip, like an editor's arrange menu.
    @ViewBuilder
    func clipArrangeMenu(_ clip: TimelineOverlayClip) -> some View {
        if groupSelectionCount > 1, multiSelection.contains(clip.kind.selection(id: clip.id)) {
            Button(String(format: appLocalized("删除所选（%lld 项）"), Int64(groupSelectionCount)), role: .destructive) {
                removeGroupSelection()
            }
            Divider()
        }
        let target = clip.kind.selection(id: clip.id)
        Button(appLocalized("在播放头分割")) {
            guard clip.timing.canSplitOverlay(at: effectiveTimelineEditTime) else { return }
            selectSingleContextClip(target)
            splitCurrentTimelineSelectionAtPlayhead()
        }
        .disabled(!clip.timing.canSplitOverlay(at: effectiveTimelineEditTime))
        if clip.kind == .video, let video = editorStore.project.timeline.videoClips.first(where: { $0.id == clip.id }) {
            timelinePlaybackRateMenu(currentRate: video.playbackRate, isOverlay: true) { rate in
                do {
                    try editorStore.setOverlayPlaybackRate(rate, id: video.id)
                    activateTimelineSelection(.videoClip(video.id), extendingWith: [])
                } catch {
                    onError(error.localizedDescription)
                }
            }
        }
        Button(appLocalized("删除"), role: .destructive) {
            guard let item = EditorTimelineDeleteTarget(selection: target) else { return }
            selectSingleContextClip(target)
            removeTimelineTarget(item)
        }
        Divider()
        switch clip.kind {
        case .video, .sticker, .animation:
            Button(appLocalized("置于顶层")) { moveClip(clip, .front) }
            Button(appLocalized("上移一层")) { moveClip(clip, .forward) }
            Button(appLocalized("下移一层")) { moveClip(clip, .backward) }
            Button(appLocalized("置于底层")) { moveClip(clip, .back) }
        case .audio:
            Button(appLocalized("移到上一条音轨")) { moveAudioClip(clip, by: -1) }.disabled(clip.audioLane == 0)
            Button(appLocalized("移到下一条音轨")) { moveAudioClip(clip, by: 1) }
        default:
            EmptyView()
        }
        Divider()
        Button(appLocalized("整理轨道")) {
            commitTimelineEdit(editorStore, action: "整理轨道") { $0.organizeTracks() }
        }
    }

    /// Only clips near the viewport become views. A long transcript can put
    /// hundreds of subtitles in one row; materializing all of them made every
    /// selection, hover and drag re-diff the whole document. The row gesture,
    /// hover and menu still read the complete `clips` array.
    private func viewportClips(
        _ clips: EditorTimelineOverlayRow,
        width: CGFloat,
        duration: TimeInterval
    ) -> [TimelineOverlayClip] {
        let range = EditorTimelineViewportPresentation.bufferedTimeRange(
            documentWidth: width,
            duration: duration,
            visibleRange: clampedTimelineVisibleDocumentRange(width: width)
        )
        let dragged = overlayTimelineDrag?.id
        let selected = editorStore.timelineFocus.overlay
        // A picked-up card has its own viewport layer. The preview clock may
        // still sample this edit without displacing the original underneath.
        let live = overlayUsesSurface ? nil : editorStore.timelinePreview.project(for: editorStore.interaction?.id)?.timeline
        let ripple: (ids: Set<UUID>, delta: Double)? = {
            guard let drag = overlayTimelineDrag, !drag.rippleFollowerIDs.isEmpty,
                  let hold = live?.videoClips.first(where: { $0.id == drag.id }) else { return nil }
            return (drag.rippleFollowerIDs, hold.timing.duration - drag.original.duration)
        }()
        // Retain live edits even if the original position is offscreen.
        // A reorder already has an index of its projected times. Only an
        // unprojected freeze-frame ripple can move arbitrary hidden followers.
        let candidates: [Int]
        if ripple != nil {
            candidates = Array(clips.indices)
        } else {
            var targets = Array(overlayGroupOriginals.keys)
            if let selected { targets.append(selected) }
            if let drag = overlayTimelineDrag { targets.append(drag.kind.selection(id: drag.id)) }
            candidates = clips.candidates(in: range, retaining: targets)
        }
        return candidates.compactMap { index in
            var clip = clips[index]
            if let ripple, ripple.ids.contains(clip.id) {
                clip.timing.startTime += ripple.delta
            }
            let selection = clip.kind.selection(id: clip.id)
            if let live, clip.id == dragged || selection == selected || overlayGroupOriginals[selection] != nil,
               let timing = persistedOverlayTiming(kind: clip.kind, id: clip.id, timeline: live) {
                clip.timing = timing
                if clip.kind == .subtitle, let cue = live.subtitleCues.first(where: { $0.id == clip.id }) { clip.title = cue.text }
                if clip.kind == .audio, let audio = live.audioClips.first(where: { $0.id == clip.id }) {
                    clip.sourceStart = audio.sourceStart
                    clip.playbackRate = audio.playbackRate
                } else if let drag = overlayTimelineDrag, drag.id == clip.id, drag.mode == .leading {
                    clip.sourceStart = drag.leadingSourceStart(at: timing.startTime)
                }
            }
            guard (clip.timing.endTime >= range.lowerBound && clip.timing.startTime <= range.upperBound)
                || clip.id == dragged || selection == selected else { return nil }
            return clip
        }
    }

    private func overlayClipRow(
        clips: EditorTimelineOverlayRow,
        width: CGFloat,
        duration: TimeInterval,
        clipRowHeight: CGFloat,
        rowTop: CGFloat,
        creationLane: TimelineLane?,
        drawsMarqueeOnEmptyDrag: Bool
    ) -> some View {
        let started = EditorUpdateDiagnostics.shared?.start()
        defer { EditorUpdateDiagnostics.shared?.record(.overlayViewport, since: started) }
        let visibleClips = viewportClips(clips, width: width, duration: duration)
        let viewport = clampedTimelineVisibleDocumentRange(width: width)
        let scale = width / max(duration, 0.001)
        let files = timelineFiles?.inputs
        let gap = recordingDropPreview.gap
        let allowsImages = editorIsActive && !playbackController.isPlaying
        let focused = editorStore.timelineFocus.overlay
        let selected = multiSelection
        let hovered = hoveredOverlaySelection
        let drag = overlayTimelineDrag
        let reorder = primaryReorderDraft
        let following = primaryVisualTransferTarget == nil
        let window = TimelineLaneWindow(documentWidth: width, viewport: viewport, scale: scale)
        let layers = TimelineOverlayLayers(visibleClips, compact: clips.count >= 12 && gap == nil && reorder == nil) { clip in
            let selection = clip.kind.selection(id: clip.id)
            return focused == selection || selected.contains(selection) || hovered == selection
                || drag?.id == clip.id || overlayGroupOriginals[selection] != nil
                // While playing we only display previously decoded posters.
                // Mount an image loader if one is needed when playback stops.
                || (allowsImages && clip.isFilm && clip.sourcePath != nil && clip.timing.duration * scale >= 24)
        }
        let grip: TimelineOverlayClip? = selected.count <= 1 ? visibleClips.first(where: {
            $0.kind.selection(id: $0.id) == focused && $0.timing.duration / max(duration, 0.001) * width < TimelineTrimGrip.minimumInsideWidth
        }) : nil
        let gripRect = grip.map {
            CGRect(x: $0.timing.startTime / max(duration, 0.001) * width, y: rowTop,
                   width: max($0.timing.duration / max(duration, 0.001) * width, 3), height: clipRowHeight)
        }
        return ZStack(alignment: .topLeading) {
            // Match the zoom lane's layout contract: the lane itself owns the
            // complete 0...duration coordinate space.  Offset clip views are
            // only visual occupants of that space; their intrinsic widths must
            // never determine the row origin or its gesture coordinates.
            Color.clear
                .frame(width: width, height: clipRowHeight)
                .allowsHitTesting(false)

            if !layers.drawn.isEmpty {
                TimelineLaneDrawing(content: TimelineOverlayDrawing(
                    window: window, clips: layers.drawn, inputs: files ?? [:]))
                    .equatable()
                    .frame(width: window.width, height: clipRowHeight)
                    .allowsHitTesting(false)
                    .accessibilityChildren {
                        ZStack(alignment: .topLeading) {
                            ForEach(layers.drawn) { clip in
                                Button(String(format: appLocalized("%@片段"), clip.title)) {
                                    activateTimelineSelection(clip.kind.selection(id: clip.id))
                                }
                                .frame(width: max(3, clip.timing.duration * scale), height: clipRowHeight)
                                .offset(x: clip.timing.startTime * scale - window.origin)
                                .accessibilityValue(String(format: appLocalized("开始 %.2f 秒，时长 %.2f 秒"),
                                                           clip.timing.startTime, clip.timing.duration))
                            }
                        }
                        .frame(width: window.width, height: clipRowHeight, alignment: .topLeading)
                    }
                    .offset(x: window.origin)
            }
            ForEach(layers.controls) { clip in
                let placement = TimelineProjectedClip(start: clip.timing.startTime, end: clip.timing.endTime,
                    scale: scale, minimum: 3, gap: gap,
                    splitAtCut: clip.kind == .video)
                let x = placement.x
                let clipWidth = placement.width
                let selection = clip.kind.selection(id: clip.id)
                let isSelected = focused == selection || selected.contains(selection)
                let isHovered = hovered == selection
                let isHeld = drag?.id == clip.id && drag?.kind == clip.kind
                let onSurface = isHeld && overlayUsesSurface
                let emphasis: EditorTimelineClipEmphasis = onSurface ? .idle : .resolve(
                    isEditing: isHeld,
                    isSelected: isSelected,
                    isHovered: isHovered
                )
                let hue = clip.hue
                let isFollowingPrimary = following
                    && reorder?.attachedOverlayOwners[clip.id] != nil
                let isOverlayMoving = isHeld && drag?.mode == .move
                // Resizing the outer frame reflows Text at its native size.
                // Rebuild the content only when a detail actually appears or
                // disappears, not for every new x coordinate in a zoom gesture.
                let key = OverlayCellKey(clip, placement: placement, scale: scale, viewport: viewport,
                                         selected: isSelected, emphasis: emphasis,
                                         moving: (isOverlayMoving && !onSurface) || isFollowingPrimary,
                                         files: files, allowsImages: allowsImages)
                EditorTimelineCell(key: key) {
                    Color.clear
                        .overlay {
                            if clip.isFilm, let input = key.source {
                                InsertedMediaFilmstrip(media: clip.filmSource(input), input: input,
                                    sourceStart: clip.sourceStart, sourceDuration: clip.timing.duration * clip.playbackRate,
                                    visibleRange: key.filmRange, priorityRange: key.filmRange, isEnabled: key.loadsImage)
                            }
                        }
                        .overlay(alignment: .leading) {
                            OverlayCellLabel(key: key, hue: hue)
                                .frame(width: key.visibleWidth)
                                .offset(x: key.leading)
                        }
                        .editorTimelineHueClip(hue, emphasis: key.emphasis, showsHandles: key.showsHandles,
                                               hasFilm: clip.isFilm && key.source != nil)
                        .contentShape(Rectangle())
                        .editorClipDragFeedback(key.moving)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(String(format: appLocalized("%@片段"), clip.title))
                        .accessibilityValue(String(format: appLocalized("开始 %.2f 秒，时长 %.2f 秒"),
                                                   clip.timing.startTime, clip.timing.duration))
                        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                        .accessibilityAction { activateTimelineSelection(selection) }
                }
                .equatable()
                .frame(width: clipWidth, height: clipRowHeight)
                .projectingSplit(placement)
                .opacity(onSurface && isOverlayMoving ? 0 : 1)
                .timelineSlotOffset(x: x, y: isOverlayMoving && clip.kind.changesLaneByDrag ? overlayDragOffsetY : 0,
                                    reordering: reorder != nil)
                .transition(.identity)
                .zIndex(isFollowingPrimary ? 5 : emphasis == .editing ? 4 : isSelected ? 3 : isHovered ? 1 : 0)
            }
        }
        .frame(width: width, height: clipRowHeight, alignment: .leading)
        // Audio rows explicitly route blank presses to the marquee.
        .contentShape(creationLane != nil || drawsMarqueeOnEmptyDrag
            ? AnyShape(Rectangle())
            : AnyShape(TimelineClipsShape(ranges: visibleClips.map {
                CGFloat($0.timing.startTime / max(duration, 0.001)) * width
                    ... CGFloat($0.timing.endTime / max(duration, 0.001)) * width
            }, grip: gripRect)))
        // EDT-062: hover, menu and tooltip live on the row, not on each clip.
        // Hundreds of per-clip AppKit bridges (menus, tracking areas, tooltips)
        // made opening a project with many subtitles take seconds.
        .onContinuousHover { phase in
            switch phase {
            case let .active(point):
                let clip = overlayClip(at: point.x, clips: visibleClips, timelineWidth: width, duration: duration)
                let selection = clip.map { $0.kind.selection(id: $0.id) }
                if hoveredOverlaySelection != selection { hoveredOverlaySelection = selection }
            case .ended:
                if let hovered = hoveredOverlaySelection, visibleClips.contains(where: { $0.kind.selection(id: $0.id) == hovered }) {
                    hoveredOverlaySelection = nil
                }
            }
        }
        .contextMenu {
            EditorDeferredMenuContent {
                // A zoom or a track scroll can put a different clip under a
                // stationary pointer without delivering another hover event.
                let pressed: TimelineOverlayClip? = if let time = clipboardContextTime {
                    overlayClip(at: time * scale, clips: visibleClips, timelineWidth: width, duration: duration)
                } else {
                    visibleClips.first { $0.kind.selection(id: $0.id) == hoveredOverlaySelection }
                }
                if let clip = pressed {
                    clipArrangeMenu(clip)
                    Divider()
                    clipClipboardMenu(for: clip.kind.selection(id: clip.id))
                    videoAudioMenu(for: clip.kind.selection(id: clip.id))
                } else {
                    timelineContextMenu()
                }
            }
        }
        .help(appLocalized("拖动中部移动；拖动两端调整时长"))
        // The lane owns the gesture. A clip must never be both the moving
        // visual and the coordinate system that interprets that movement.
        .gesture(overlayTrackGesture(
            clips: clips.clips,
            timelineWidth: width,
            duration: duration,
            rowTop: rowTop, rowHeight: clipRowHeight, grip: grip, gripRect: gripRect,
            drawsMarqueeOnEmptyDrag: drawsMarqueeOnEmptyDrag, creationLane: creationLane
        ))
    }

    func overlayTrackGesture(
        clips: [TimelineOverlayClip],
        timelineWidth: CGFloat,
        duration: TimeInterval,
        rowTop: CGFloat = 0, rowHeight: CGFloat = 0,
        grip: TimelineOverlayClip? = nil, gripRect: CGRect? = nil,
        drawsMarqueeOnEmptyDrag: Bool = false, creationLane: TimelineLane? = nil
    ) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(editorTimelineDocumentCoordinateSpace))
            .onChanged { value in
                if overlayPointerPress == nil {
                    let hit = overlayClip(at: value.startLocation.x, clips: clips,
                                          timelineWidth: timelineWidth, duration: duration)
                    let onGrip = gripRect.flatMap { TimelineTrimGrip.leadingEdge(at: value.startLocation, in: $0) } != nil
                    let selected = hit ?? (onGrip ? grip : nil)
                    overlayPointerPress = EditorOverlayPointerPress(
                        selection: selected.map { $0.kind.selection(id: $0.id) }, modifiers: timelinePressModifiers,
                        grip: onGrip ? grip : nil)
                }
                guard var press = overlayPointerPress else { return }
                if drawsMarqueeOnEmptyDrag, press.selection == nil {
                    updateTimelineMarquee(from: value.startLocation, to: value.location,
                                          width: timelineWidth, duration: duration)
                    return
                }
                if press.selection != nil, !press.didDrag {
                    guard hypot(value.translation.width, value.translation.height) >= 3 else { return }
                    press.didDrag = true
                    overlayPointerPress = press
                }
                if overlayTimelineDrag == nil, overlayCreateRange == nil {
                    overlayCreateLane = creationLane
                    beginOverlayTimelineDrag(
                        at: value.startLocation.x,
                        clips: clips,
                        timelineWidth: timelineWidth,
                        duration: duration
                    )
                }
                if gestureOwnership.activeIntent == .overlayCreate {
                    let start = overlayCreateStart ?? EditorTimelineMath.clampedTime(atX: Double(value.startLocation.x),
                        width: Double(timelineWidth), duration: duration)
                    let end = magneticTime(EditorTimelineMath.clampedTime(atX: Double(value.location.x),
                        width: Double(timelineWidth), duration: duration), width: timelineWidth, duration: duration)
                    overlayCreateRange = min(start, end)...max(start, end)
                    return
                }
                updateOverlayPointer(value, width: timelineWidth, duration: duration,
                                     rowTop: rowTop, rowHeight: rowHeight)
            }
            .onEnded { value in
                EditorDragFrameCoalescer.shared.flush()
                let press = overlayPointerPress
                defer {
                    overlayPointerPress = nil
                    overlayGroupOriginals = [:]
                    overlayDragOriginY = nil
                    mainTrackDropX = nil
                    overlayUsesSurface = false
                    interactionMotion.overlayTiming = nil
                    interactionMotion.overlayClip = nil
                }
                if drawsMarqueeOnEmptyDrag, let press, press.selection == nil {
                    finishTimelineBackgroundPress(from: value.startLocation, to: value.location,
                                                  width: timelineWidth, duration: duration)
                    return
                }
                if let press, let selection = press.selection, !press.didDrag {
                    activateTimelineSelection(selection, extendingWith: press.modifiers)
                    return
                }
                if gestureOwnership.activeIntent == .overlayCreate, let range = overlayCreateRange {
                    overlayCreateRange = nil
                    overlayCreateStart = nil
                    overlayCreateLane = nil
                    endTimelineGesture(.overlayCreate)
                    let isDrawnRange = EditorTimelineRangeCreationPolicy.shouldCommit(
                        horizontalTranslation: value.translation.width)
                    if !isDrawnRange && emptyClickClearsSelection { return }
                    let length = isDrawnRange ? max(range.upperBound - range.lowerBound, 0.08) : 3
                    let start = min(range.lowerBound, max(duration - length, 0))
                    let timing = OverlayTiming(startTime: start, duration: min(length, duration - start))
                    playbackController.pause()
                    do {
                        if creationLane == .screenEffects {
                            let id = try editorStore.addScreenEffect(timing)
                            activateTimelineSelection(.screenEffect(id))
                        } else if creationLane == .effects {
                            let clip = MosaicClip(timing: timing)
                            var timeline = editorStore.project.timeline
                            timeline.mosaicClips.append(clip)
                            try editorStore.replaceTimeline(with: timeline, actionName: "添加柔化")
                            activateTimelineSelection(.mosaic(clip.id))
                        }
                    } catch { onError(error.localizedDescription) }
                    return
                }
                guard let drag = overlayTimelineDrag else { return }
                let intent = EditorTimelineGestureIntent.overlay(
                    drag.kind,
                    drag.id,
                    drag.mode
                )
                guard gestureOwnership.activeIntent == intent, editorStore.interaction?.id == timelineInteractionID else {
                    cancelActiveTimelineGesture()
                    return
                }
                // Mouse-up can carry a newer position than the last display tick.
                updateOverlayPointer(value, width: timelineWidth, duration: duration,
                                     rowTop: rowTop, rowHeight: rowHeight)
                EditorDragFrameCoalescer.shared.flush()
                let laneTarget = overlayDragTarget
                if laneTarget == .mainTrack {
                    let released = drag.original.startTime + Double(value.translation.width / max(timelineWidth, 1)) * duration
                    let time = magneticTime(min(max(released, 0), duration), width: timelineWidth, duration: duration)
                    overlayTimelineDrag = nil; overlayDragTarget = nil; overlayDragOffsetY = 0; mainTrackDropX = nil
                    interactionMotion.surface?.cancel()
                    editorStore.cancelInteraction()
                    endTimelineGesture(intent)
                    moveVisualToMain(drag.id, at: time)
                    return
                }
                // Keep the document exact and let only the pickup settle.
                if laneTarget == nil { interactionMotion.surface?.land() }
                else { interactionMotion.surface?.cancel() }
                var instant = Transaction(animation: nil)
                instant.disablesAnimations = true
                withTransaction(instant) {
                    overlayTimelineDrag = nil
                    overlayDragTarget = nil
                    overlayDragOffsetY = 0
                    guard gestureOwnership.activeIntent == intent else { return }
                    if let laneTarget {
                        let selection = drag.kind.selection(id: drag.id)
                        editorStore.updateTimelineInteraction { editorStore.assign(selection, to: laneTarget, in: &$0.timeline) }
                    }
                    commitOverlayTimelineDrag(drag)
                    endTimelineGesture(intent)
                }
            }
    }

    private func updateOverlayPointer(_ value: DragGesture.Value, width timelineWidth: CGFloat,
                                      duration: TimeInterval, rowTop: CGFloat, rowHeight: CGFloat) {
        guard let drag = overlayTimelineDrag else { return }
        let intent = EditorTimelineGestureIntent.overlay(
            drag.kind,
            drag.id,
            drag.mode
        )
        guard gestureOwnership.activeIntent == intent else { return }
        let rawDelta = TimeInterval(value.translation.width / max(timelineWidth, 1)) * duration
        let delta = magneticDelta(rawDelta, start: drag.original.startTime,
            end: drag.original.endTime, mode: drag.mode, width: timelineWidth, duration: duration,
            followingEndOffsets: drag.followingEndOffsets)
        var timing = adjustedOverlayTiming(
            original: drag.original,
            mode: drag.mode,
            delta: delta,
            timelineDuration: drag.isFreezeFrame && drag.mode == .trailing ? max(duration, drag.original.endTime + delta) : duration,
            minimumLeadingStartTime: drag.minimumLeadingStartTime,
            maximumTrailingEndTime: drag.maximumTrailingEndTime
        )
        if drag.kind == .subtitle, let constraints = drag.subtitleConstraints {
            if drag.mode == .move, !overlayGroupOriginals.isEmpty {
                let moved = constraints.resolvedGroupDelta(wanted: timing.startTime - drag.original.startTime)
                timing.startTime = drag.original.startTime + moved
            } else {
                timing = constraints.resolvedSingle(timing, original: drag.original, mode: drag.mode)
            }
        } else if drag.kind == .subtitle, drag.mode == .move, !overlayGroupOriginals.isEmpty {
            let originals = [drag.kind.selection(id: drag.id): drag.original].merging(overlayGroupOriginals) { a, _ in a }
            let moved = EditorSubtitleTrackPlacement.groupDelta(
                wanted: timing.startTime - drag.original.startTime, originals: Array(originals.values),
                subtitles: originals.compactMap { selection, timing in
                    if case .subtitle = selection { return timing }
                    return nil
                },
                others: editorStore.project.timeline.subtitleCues
                    .filter { originals[.subtitle($0.id)] == nil }.map(\.timing), duration: duration)
            timing.startTime = drag.original.startTime + moved
        } else if drag.kind == .subtitle {
            timing = EditorSubtitleTrackPlacement.resolve(
                timing, original: drag.original, mode: drag.mode,
                others: editorStore.project.timeline.subtitleCues
                    .filter { $0.id != drag.id }.map(\.timing),
                duration: duration
            )
        }
        timelineSnap.validate(edges: drag.mode.movingEdges(start: timing.startTime, end: timing.endTime,
            followingEndOffsets: drag.followingEndOffsets))
        let clip = interactionMotion.overlayClip
        let vertical = drag.mode == .move && drag.kind.changesLaneByDrag ? value.translation.height : 0
        var presented = false
        if let clip, overlayGroupOriginals.isEmpty, !(drag.isFreezeFrame && drag.mode == .trailing),
           rowHeight > 0, let surface = interactionMotion.surface {
            let scale = timelineWidth / max(duration, 0.001)
            let frame = CGRect(x: drag.original.startTime * scale, y: rowTop,
                               width: max(drag.mode == .move ? 3 : 0, drag.original.duration * scale), height: rowHeight)
            presented = surface.present(id: drag.id, frame: frame,
                hue: clip.hue, mode: drag.mode,
                start: timing.startTime * scale, end: timing.endTime * scale, scale: scale,
                yOffset: vertical, cursor: value.location.x, caption: timelineTimestamp(timing.startTime))
        }
        if overlayUsesSurface != presented { overlayUsesSurface = presented }
        if !presented && overlayDragOffsetY != vertical { overlayDragOffsetY = vertical }
        if drag.mode == .move, drag.kind.changesLaneByDrag, let clip, let origin = overlayDragOriginY {
            let target = abs(vertical) > 8 ? laneDropTarget(for: clip, atY: origin + vertical) : nil
            let next = target.flatMap { target -> EditorDropLane? in
                if case let .layer(n) = target, clip.lane.visualLayer == n { return nil }
                if case let .audio(n) = target, lane(of: clip) == .audio(n) { return nil }
                return target
            }
            if overlayDragTarget != next { overlayDragTarget = next }
            if next == .mainTrack {
                let time = min(max(drag.original.startTime + delta, 0), duration)
                mainTrackDropX = CGFloat(time / max(duration, 0.001)) * timelineWidth
            } else if mainTrackDropX != nil { mainTrackDropX = nil }
        }
        guard interactionMotion.overlayTiming != timing else { return }
        interactionMotion.overlayTiming = timing
        let owner = timelineInteractionID
        EditorDragFrameCoalescer.shared.submit {
            guard let owner, editorStore.interaction?.id == owner, overlayTimelineDrag?.id == drag.id else { return }
            updateOverlayTimingDraft(drag: drag, timing: timing)
        }
    }

    private func overlayClip(at x: CGFloat, clips: [TimelineOverlayClip],
                             timelineWidth: CGFloat, duration: TimeInterval) -> TimelineOverlayClip? {
        var topmost: TimelineOverlayClip?
        for clip in clips.reversed() {
            let startX = CGFloat(clip.timing.startTime / max(duration, 0.001)) * timelineWidth
            let clipWidth = max(CGFloat(clip.timing.duration / max(duration, 0.001)) * timelineWidth, 3)
            guard x >= startX && x <= startX + clipWidth else { continue }
            if editorStore.selection == clip.kind.selection(id: clip.id) { return clip }
            if topmost == nil { topmost = clip }
        }
        return topmost
    }

    func beginOverlayTimelineDrag(
        at x: CGFloat, clips: [TimelineOverlayClip], timelineWidth: CGFloat, duration: TimeInterval
    ) {
        guard gestureOwnership.activeIntent == nil else { return }
        guard let clip = overlayPointerPress?.grip ?? overlayClip(at: x, clips: clips, timelineWidth: timelineWidth, duration: duration) else {
            prepareEmptyTimelineClick()
            guard beginTimelineGesture(.overlayCreate) else { return }
            let start = EditorTimelineMath.clampedTime(atX: Double(x), width: Double(timelineWidth), duration: duration)
            let snapped = magneticTime(start, width: timelineWidth, duration: duration)
            overlayCreateStart = snapped
            overlayCreateRange = snapped...snapped
            return
        }
        let startX = CGFloat(
            clip.timing.startTime / max(duration, 0.001)
        ) * timelineWidth
        let clipWidth = max(
            CGFloat(clip.timing.duration / max(duration, 0.001))
                * timelineWidth,
            3
        )
        let localX = x - startX
        let edgeWidth = min(max(clipWidth * 0.14, 5), 8)
        let mode: EditorMotionTimelineEditMode
        if overlayPointerPress?.grip?.id == clip.id {
            mode = localX < 0 ? .leading : .trailing
        } else if clipWidth >= edgeWidth * 2 + 12, localX <= edgeWidth {
            mode = .leading
        } else if clipWidth >= edgeWidth * 2 + 12,
                  localX >= clipWidth - edgeWidth {
            mode = .trailing
        } else {
            mode = .move
        }
        let intent = EditorTimelineGestureIntent.overlay(clip.kind, clip.id, mode)
        guard beginTimelineGesture(intent),
              let timing = persistedOverlayTiming(kind: clip.kind, id: clip.id)
        else {
            endTimelineGesture(intent)
            return
        }
        playbackController.pause(revealingPlayhead: false)
        let selection = clip.kind.selection(id: clip.id)
        if !multiSelection.contains(selection) {
            let modifiers = overlayPointerPress?.modifiers ?? []
            if modifiers.contains(.shift) || modifiers.contains(.command) { toggleInMultiSelection(selection, modifiers: modifiers) }
            else { multiSelection = [] }
        }
        if mode == .move && multiSelection.contains(selection) {
            overlayGroupOriginals = groupOverlayTimings(excluding: selection)
        } else if !overlayGroupOriginals.isEmpty {
            overlayGroupOriginals = [:]
        }
        overlayDragOriginY = mode == .move && clip.kind.changesLaneByDrag ? clipCenterY(clip) : nil
        editorStore.beginInteraction(tool: .select, selection: selection)
        timelineInteractionID = editorStore.interaction?.id
        var drag = EditorOverlayTimelineDrag(
            kind: clip.kind,
            id: clip.id,
            mode: mode,
            original: timing
        )
        let timeline = editorStore.project.timeline
        switch clip.kind {
        case .sticker:
            if let c = timeline.stickerClips.first(where: { $0.id == clip.id }) {
                drag.sourceStart = c.sourceStart; drag.playbackRate = c.playbackRate
                if mode == .leading, c.relativePath.lowercased().hasSuffix(".gif") {
                    let url = ProjectFiles.url(c.relativePath)
                    drag.stickerLoopDuration = ImageMediaFrameCache.shared.information(at: url)?.animationDuration
                }
            }
        case .animation:
            if let c = timeline.animationClips.first(where: { $0.id == clip.id }) {
                drag.sourceStart = c.timeOffset; drag.playbackRate = c.playbackRate
                drag.isTitleScene = c.titleSceneID != nil
            }
        case .video:
            if let c = timeline.videoClips.first(where: { $0.id == clip.id }) {
                drag.isFreezeFrame = c.isFreezeFrame
                drag.sourceFileEnd = c.sourceFileEnd
                drag.sourceStart = c.sourceStart; drag.playbackRate = c.playbackRate
                if c.isFreezeFrame, mode == .trailing {
                    drag.captureFreezeFollowers(on: c.layerIndex, clips: overlayTimelineClips)
                }
            }
        case .audio:
            if let c = timeline.audioClips.first(where: { $0.id == clip.id }) {
                drag.sourceStart = c.sourceStart; drag.playbackRate = c.playbackRate
            }
        case .subtitle:
            if mode == .move, !overlayGroupOriginals.isEmpty {
                let originals = [clip.kind.selection(id: clip.id): timing].merging(overlayGroupOriginals) { a, _ in a }
                let subtitles = originals.compactMap { sel, t -> OverlayTiming? in
                    if case .subtitle = sel { return t }
                    return nil
                }
                let others = timeline.subtitleCues.filter { originals[.subtitle($0.id)] == nil }.map(\.timing)
                drag.subtitleConstraints = EditorSubtitleDragConstraints.forGroup(
                    originals: Array(originals.values),
                    subtitles: subtitles,
                    others: others,
                    duration: duration
                )
            } else {
                let others = timeline.subtitleCues.filter { $0.id != clip.id }.map(\.timing)
                drag.subtitleConstraints = EditorSubtitleDragConstraints.forSingle(
                    original: timing,
                    others: others,
                    duration: duration
                )
            }
        default: break
        }
        interactionMotion.overlayClip = clip
        overlayTimelineDrag = drag
    }

    func persistedOverlayTiming(
        kind: EditorOverlayTimelineKind,
        id: UUID,
        timeline suppliedTimeline: ProjectTimeline? = nil
    ) -> OverlayTiming? {
        let timeline = suppliedTimeline ?? editorStore.project.timeline
        switch kind {
        case .screenEffect:
            return timeline.screenEffectClips.first(where: { $0.id == id })?.timing
        case .mosaic:
            return timeline.mosaicClips
                .first(where: { $0.id == id })?.timing
        case .sticker:
            return timeline.stickerClips
                .first(where: { $0.id == id })?.timing
        case .animation:
            return timeline.animationClips
                .first(where: { $0.id == id })?.timing
        case .audio:
            return timeline.audioClips
                .first(where: { $0.id == id })?.timing
        case .subtitle:
            return timeline.subtitleCues
                .first(where: { $0.id == id })?.timing
        case .video:
            return timeline.videoClips
                .first(where: { $0.id == id })?.timing
        }
    }

    func adjustedOverlayTiming(
        original: OverlayTiming,
        mode: EditorMotionTimelineEditMode,
        delta: TimeInterval,
        timelineDuration: TimeInterval,
        minimumLeadingStartTime: TimeInterval = 0,
        maximumTrailingEndTime: TimeInterval = .infinity
    ) -> OverlayTiming {
        EditorOverlayTimingEditing.adjustedTiming(
            original: original,
            mode: mode,
            delta: delta,
            timelineDuration: timelineDuration,
            minimumLeadingStartTime: minimumLeadingStartTime,
            maximumTrailingEndTime: maximumTrailingEndTime
        )
    }

    func updateOverlayTimingDraft(
        drag: EditorOverlayTimelineDrag,
        timing: OverlayTiming
    ) {
        if drag.isFreezeFrame, drag.mode == .trailing {
            do {
                let resized = try ProjectTimelineEditing.resizeOverlayFreeze(in: editorStore.project.timeline,
                    id: drag.id, duration: timing.duration, tail: FreezeFrameMedia.tail, sourceDurations: sourceDurations)
                editorStore.updateTimelineInteraction { $0.timeline = resized }
            } catch { onError(appErrorDescription(error)) }
            return
        }
        let groupDelta = timing.startTime - drag.original.startTime
        let groupOriginals = overlayGroupOriginals
        let outputDuration = timelineDuration
        let affectsCanvas = drag.kind != .audio || groupOriginals.keys.contains { item in
            if case .audioClip = item { return false }
            return true
        }
        editorStore.updateTimelineInteraction(affectsCanvas: affectsCanvas, updatesTimeline: !overlayUsesSurface) { project in
            // The rest of a group selection moves by the same amount.
            for (item, original) in groupOriginals {
                var moved = original
                moved.startTime = min(max(original.startTime + groupDelta, 0), max(outputDuration - original.duration, 0))
                Self.setOverlayTiming(moved, of: item, in: &project.timeline)
            }
            switch drag.kind {
            case .screenEffect:
                Self.setOverlayTiming(timing, of: .screenEffect(drag.id), in: &project.timeline)
            case .mosaic:
                guard let index = project.timeline.mosaicClips.firstIndex(where: {
                    $0.id == drag.id
                }) else { return }
                project.timeline.mosaicClips[index].timing = timing
            case .sticker:
                guard let index = project.timeline.stickerClips.firstIndex(where: {
                    $0.id == drag.id
                }) else { return }
                project.timeline.stickerClips[index].timing = timing
                if drag.mode == .leading {
                    project.timeline.stickerClips[index].sourceStart = drag.leadingSourceStart(at: timing.startTime)
                }
            case .animation:
                guard let index = project.timeline.animationClips.firstIndex(where: {
                    $0.id == drag.id
                }) else { return }
                project.timeline.animationClips[index].timing = timing
                if drag.mode == .leading {
                    project.timeline.animationClips[index].timeOffset = drag.leadingSourceStart(at: timing.startTime)
                }
                if drag.mode != .move, drag.isTitleScene {
                    project.timeline.animationClips[index].updateTitleSpan()
                }
            case .audio:
                guard let index = project.timeline.audioClips.firstIndex(where: {
                    $0.id == drag.id
                }) else { return }
                project.timeline.audioClips[index].timing = timing
                if drag.mode == .leading {
                    project.timeline.audioClips[index].sourceStart = drag.leadingSourceStart(at: timing.startTime)
                }
            case .subtitle:
                guard let index = project.timeline.subtitleCues.firstIndex(where: {
                    $0.id == drag.id
                }) else { return }
                project.timeline.subtitleCues[index].timing = timing
            case .video:
                guard let index = project.timeline.videoClips.firstIndex(where: {
                    $0.id == drag.id
                }) else { return }
                project.timeline.videoClips[index].timing = timing
                if drag.mode == .leading {
                    project.timeline.videoClips[index].sourceStart = drag.leadingSourceStart(at: timing.startTime)
                }
            }
        }
    }

    func commitOverlayTimelineDrag(_ drag: EditorOverlayTimelineDrag) {
        do {
            _ = try editorStore.commitInteraction(
                actionName: drag.mode == .move
                    ? drag.kind.moveActionName
                    : drag.kind.resizeActionName
            )
            // A move/resize is not an instruction to seek to this object.
        } catch {
            editorStore.cancelInteraction()
            onError(error.localizedDescription)
        }
    }
}

private struct OverlayCellKey: Equatable {
    let clip: TimelineOverlayClip
    let selected: Bool
    let emphasis: EditorTimelineClipEmphasis
    let moving: Bool
    let showsHandles: Bool
    let showsTitle: Bool
    let compact: Bool
    let showsSymbol: Bool
    let source: EditorMediaInput?
    let loadsImage: Bool
    let filmRange: ClosedRange<CGFloat>?
    let leading: CGFloat
    let visibleWidth: CGFloat?

    init(_ original: TimelineOverlayClip, placement: TimelineProjectedClip, scale: CGFloat,
         viewport: ClosedRange<CGFloat>, selected: Bool, emphasis: EditorTimelineClipEmphasis,
         moving: Bool, files: [String: EditorMediaInput]?, allowsImages: Bool) {
        self.selected = selected
        self.emphasis = emphasis
        self.moving = moving
        showsHandles = placement.width >= TimelineTrimGrip.minimumInsideWidth

        // A label follows the visible portion of a long clip. Limit waveform
        // drawing to those same pixels without stretching the source audio.
        let window = placement.labelWindow(in: viewport)
        leading = window?.lowerBound ?? 0
        visibleWidth = window.map { $0.upperBound - $0.lowerBound }
        let width = visibleWidth ?? placement.width
        var displayed = original
        let audio = original.kind == .audio
        if audio, scale > 0, placement.split == nil, placement.width > 3 {
            displayed.sourceStart += leading / scale * original.playbackRate
            // Avoid changing an otherwise identical cache key on every zoom.
            if window != nil || abs(placement.width - original.timing.duration * scale) > 0.001 {
                displayed.timing.duration = width / scale
            }
        }
        clip = displayed
        showsTitle = width >= (audio ? TimelineSoundBand.titleThreshold : 42)
        compact = width >= 16
        showsSymbol = original.kind != .subtitle && width >= (original.isTitle ? 60 : 96)
        let hasSource = audio ? width >= 14 : original.isFilm && width >= 14
        source = hasSource ? original.sourcePath.flatMap { files?[$0] } : nil
        loadsImage = allowsImages && original.isFilm && source != nil
        filmRange = original.isFilm ? EditorTimelineClipGeometry.interactionRange(
            segmentOriginX: placement.x, segmentWidth: placement.width, documentRange: viewport) : nil
    }
}

/// The two audio lanes reserve their top line for the actual media name.
/// A short sound still has its full waveform when the name cannot fit.
enum TimelineSoundBand {
    static let titleThreshold: CGFloat = 48
    static let labelHeight: CGFloat = 16
    static let inset: CGFloat = 10

    static func waveRect(in box: CGRect) -> CGRect {
        let header = box.width >= titleThreshold ? labelHeight : 0
        return CGRect(x: box.minX + 1, y: box.minY + header, width: max(0, box.width - 2),
                      height: max(1, box.height - header - 2))
    }
}

/// Keep text, short cues and pictures at their natural proportions throughout a zoom.
private struct OverlayCellLabel: View {
    let key: OverlayCellKey
    let hue: EditorTimelineHue

    @ViewBuilder var body: some View {
        let clip = key.clip
        if clip.isFilm, key.source != nil {
            GeometryReader { geometry in
                let wide = geometry.size.width >= TimelineFilmBadge.nameThreshold
                if geometry.size.width >= TimelineFilmBadge.durationThreshold {
                    HStack(spacing: 4) {
                        if wide {
                            filmBadge(clip.title)
                            Spacer(minLength: 2)
                        } else {
                            Spacer(minLength: 0)
                        }
                        filmBadge(TimelineFilmBadge.duration(clip.timing.duration))
                            .fixedSize()
                    }
                    .padding(.horizontal, TimelineFilmBadge.inset)
                    .padding(.top, min(TimelineFilmBadge.inset, max(0, (geometry.size.height - TimelineFilmBadge.height) / 2)))
                }
            }
        } else if clip.kind == .audio, let input = key.source {
            GeometryReader { geometry in
                let rect = TimelineSoundBand.waveRect(in: CGRect(origin: .zero, size: geometry.size))
                TimelineAudioClipWaveform(input: input, clip: clip, ink: key.emphasis.wave)
                    .equatable()
                    .frame(width: rect.width, height: rect.height)
                    .offset(x: rect.minX, y: rect.minY)
                if key.showsTitle {
                    Text(clip.title)
                        .font(.appUI(size: 10.5, weight: .medium))
                        .foregroundStyle(key.emphasis.label)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: TimelineSoundBand.labelHeight)
                        .padding(.horizontal, TimelineSoundBand.inset)
                }
            }
        } else if key.showsTitle {
            HStack(spacing: 5) {
                if key.showsSymbol { TimelineGlyph(kind: hue.glyph, size: 13) }
                Text(clip.title)
                    .font(.appUI(size: 11.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(key.emphasis.label)
            .padding(.horizontal, key.emphasis.active ? 11 : 10)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            ZStack {
                if key.compact {
                    if clip.kind == .subtitle {
                        Text(String(clip.title.prefix(1))).font(.appUI(size: 11, weight: .medium))
                    } else {
                        TimelineGlyph(kind: hue.glyph, size: 12)
                    }
                } else {
                    Capsule().fill(key.emphasis.detail.opacity(0.52)).frame(width: 1.75, height: 10)
                }
            }
            .foregroundStyle(key.emphasis.label)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func filmBadge(_ name: String) -> some View {
        Text(name).lineLimit(1)
            .font(.appUI(size: 10.5, weight: .semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, TimelineFilmBadge.padding)
            .frame(height: TimelineFilmBadge.height)
            .background(Color.black.opacity(TimelineFilmBadge.opacity), in: RoundedRectangle(cornerRadius: 5))
    }
}

struct TimelineOverlayClip: Identifiable, Equatable {
    let id: UUID
    var timing: OverlayTiming
    var title: String
    let kind: EditorOverlayTimelineKind
    let layerIndex: Int
    var sourcePath: String? = nil
    var sourceStart: TimeInterval = 0
    var playbackRate: Double = 1
    var isEffect = false
    var isVoiceover = false
    /// Shared visual stacking layer (pictures, motion graphics, videos).
    var layer = 0
    /// Audio row for music and effects.
    var audioLane = 0
    var isMuted = false
    var isTitle = false

    var hue: EditorTimelineHue {
        isTitle ? .title : .forKind(kind, isEffect: isEffect)
    }

    var isFilm: Bool { kind == .video || (kind == .sticker && !isTitle) }

    func filmSource(_ input: EditorMediaInput) -> InsertedMedia {
        let path = input.url.path
        return InsertedMedia(path: path, fileDuration: sourceStart + timing.duration * playbackRate,
                             name: title, imagePath: kind == .sticker ? path : nil)
    }

    var lane: TimelineLane {
        switch kind {
        case .subtitle: .subtitles
        case .sticker, .animation, .video: isTitle ? .titles(layer) : .layer(layer)
        case .audio: .audio(audioLane)
        case .screenEffect: .screenEffects
        case .mosaic: .effects
        }
    }
}

/// EDT-054: visibility groups of the added-material lanes (track menu).
enum TimelinePostLane: String, CaseIterable {
    case titles, layers, subtitles, effects, audio

    // Older preferences use "layers" for the whole compositing stack.
    // Keep that key for folding, with distinct keys for the two eye buttons.
    var visibilityKey: String { self == .layers ? "pictures" : rawValue }

    var title: String {
        switch self {
        case .titles: "标题"
        case .subtitles: "字幕"
        case .layers: "画面层"
        case .effects: "画面效果"
        case .audio: "音频"
        }
    }

    var symbol: String {
        switch self {
        case .titles: "textformat"
        case .subtitles: "captions.bubble"
        case .layers: "square.3.layers.3d"
        case .effects: "circle.dotted"
        case .audio: "waveform"
        }
    }
}

/// One timeline row derived from content, like an editor track: rows appear
/// when something is on them and disappear when emptied.
enum TimelineLane: Hashable {
    case subtitles
    /// Titles and pictures can share the same compositing layer. Give each
    /// its own edit row without changing a single saved layer index.
    case titles(Int)
    case layer(Int)
    case screenEffects
    case effects
    case audio(Int)
    /// A group's name row (画面叠加 / 画面效果); folded, it shows bands.
    case groupHeader(TimelinePostLane)
    /// "还有 N 层 · 展开" below the third visible picture layer.
    case moreLayers(Int)

    var visualLayer: Int? {
        switch self {
        case let .titles(index), let .layer(index): index
        default: nil
        }
    }

    var visibilityGroup: TimelinePostLane {
        if case .titles = self { return .titles }
        return group
    }

    var group: TimelinePostLane {
        switch self {
        case .subtitles: .subtitles
        case .layer, .titles, .moreLayers: .layers
        case .screenEffects, .effects: .effects
        case .audio: .audio
        case let .groupHeader(group): group
        }
    }

    /// Rows that carry clips (not a group header or the "more" row).
    var holdsClips: Bool {
        switch self {
        case .groupHeader, .moreLayers: false
        default: true
        }
    }

    func contains(_ clip: TimelineOverlayClip) -> Bool {
        if case let .groupHeader(group) = self { return clip.lane.group == group }
        return self == clip.lane
    }
}

/// The audio file's own waveform for the part this clip plays.
struct TimelineAudioClipWaveform: View, Equatable {
    let input: EditorMediaInput
    let sourceStart: TimeInterval
    let sourceDuration: TimeInterval
    let ink: Color
    @State private var data: EditorTimelineWaveformData?

    init(input: EditorMediaInput, clip: TimelineOverlayClip, ink: Color) {
        self.input = input
        self.sourceStart = clip.sourceStart
        self.sourceDuration = clip.timing.duration * clip.playbackRate
        self.ink = ink
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.input == rhs.input
            && lhs.sourceStart == rhs.sourceStart
            && lhs.sourceDuration == rhs.sourceDuration
            && lhs.ink == rhs.ink
    }

    // sourceStart is relative to the audio track's start, just as in
    // TimelineCompositionBuilder. Leave silence after the end of a short file.
    nonisolated func sampleWindow(in data: EditorTimelineWaveformData) -> (indices: Range<Int>, fraction: Double)? {
        let length = data.sourceRange.duration
        guard data.version == input.version, !data.samples.isEmpty,
              sourceDuration.isFinite, sourceDuration > 0,
              sourceStart >= 0, sourceStart < length else { return nil }
        let end = min(sourceStart + sourceDuration, length)
        let count = Double(data.samples.count)
        let lower = Int((sourceStart / length * count).rounded(.down))
        let upper = Int((end / length * count).rounded(.up))
        guard lower < upper else { return nil }
        return (lower..<upper, min(1, (length - sourceStart) / sourceDuration))
    }

    // A slice used repeatedly in the score (music, drum hits) has the
    // same peaks until its sample range or on-screen column count changes.
    nonisolated struct Contour: Hashable {
        let version: EditorMediaFileVersion
        let indices: Range<Int>
        let count: Int
        let height: CGFloat
    }

    nonisolated func contour(in size: CGSize, data: EditorTimelineWaveformData) -> (key: Contour, width: CGFloat)? {
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite,
              let window = sampleWindow(in: data) else { return nil }
        let width = size.width * window.fraction
        let count = min(window.indices.count, max(Int(min(width.rounded(.up), 2400)), 1))
        return (Contour(version: input.version, indices: window.indices, count: count, height: size.height), width)
    }

    /// Use the same peaks and source window in the live and settled timelines.
    nonisolated func bars(in size: CGSize, data: EditorTimelineWaveformData, origin: CGPoint = .zero) -> CGPath {
        guard let slice = contour(in: size, data: data) else { return CGMutablePath() }
        return Self.path(for: slice.key, width: slice.width, data: data, origin: origin)
    }

    nonisolated static func path(for slice: Contour, width: CGFloat, data: EditorTimelineWaveformData,
                                 origin: CGPoint = .zero) -> CGPath {
        path(samples: data.samples[slice.indices], gain: data.displayGain, count: slice.count,
             width: width, height: slice.height, origin: origin)
    }

    nonisolated static func path(samples: ArraySlice<Double>, gain: Double, count: Int,
                                 width: CGFloat, height: CGFloat, origin: CGPoint) -> CGPath {
        let path = CGMutablePath()
        guard count > 0, !samples.isEmpty else { return path }
        let startIdx = samples.startIndex, endIdx = samples.endIndex
        let span = samples.count
        let step = width / CGFloat(count)
        let center = origin.y + height * 0.5
        var points = [CGPoint](repeating: .zero, count: 2 * (count + 2))
        for i in 0..<count {
            let lower = startIdx + i * span / count
            let upper = min(max(startIdx + (i + 1) * span / count, lower + 1), endIdx)
            var peak: Double = 0
            for j in lower..<upper { peak = max(peak, samples[j]) }
            let amplitude = max(height * 0.46 * CGFloat(min(peak * gain, 1)), 0.32)
            let x = origin.x + (CGFloat(i) + 0.5) * step
            points[i + 1] = CGPoint(x: x, y: center - amplitude)
            points[points.count - i - 2] = CGPoint(x: x, y: center + amplitude)
        }
        points[0] = CGPoint(x: origin.x, y: points[1].y)
        points[count + 1] = CGPoint(x: origin.x + width, y: points[count].y)
        points[count + 2] = CGPoint(x: origin.x + width, y: points[count + 3].y)
        points[points.count - 1] = CGPoint(x: origin.x, y: points[points.count - 2].y)
        path.addLines(between: points)
        path.closeSubpath()
        return path
    }

    var body: some View {
        Canvas(rendersAsynchronously: true) { context, size in
            guard let data else { return }
            let path = Path(bars(in: size, data: data))
            context.fill(path, with: .color(ink))
        }
        .task(id: input.version) {
            let result = await TimelineAudioWaveformCache.shared.waveform(for: input)
            guard !Task.isCancelled else { return }
            data = result
        }
    }
}
/// Each audio file is decoded once for the timeline, however often its clip
/// views are rebuilt (scrolling, zooming, re-rendering).
/// Keep the small index on the UI actor. AppKit can run an entire window
/// zoom synchronously before a queued read of the cache would get a turn.
/// File access and analysis stay on a background task.
@MainActor
final class TimelineAudioWaveformCache {
    static let shared = TimelineAudioWaveformCache()
    private var entries: [EditorMediaFileVersion: EditorTimelineWaveformData] = [:]
    private var loading: [EditorMediaFileVersion: Task<EditorTimelineWaveformData?, Never>] = [:]
    private var insertionOrder: [EditorMediaFileVersion] = []

    /// Copy-on-write snapshot for a live zoom. Never start an audio read
    /// from pointer movement, even if the user uncovers a new file.
    func cached() -> [EditorMediaFileVersion: EditorTimelineWaveformData] { entries }

    func waveform(for input: EditorMediaInput) async -> EditorTimelineWaveformData? {
        let key = input.version
        if let cached = entries[key] { return cached }
        if let task = loading[key] { return await task.value }
        let task = Task.detached(priority: .utility) { () -> EditorTimelineWaveformData? in
            let narration = AudioClipKind.forAsset(at: input.url.pathComponents.suffix(2).joined(separator: "/")) == .voiceover
            guard let audio = try? await MediaAnalyzer.waveformWithRange(input.url, sampleCount: 1200, narration: narration),
                  !audio.samples.isEmpty, EditorMediaFileVersion(url: input.url) == key else { return nil }
            return EditorTimelineWaveformData(version: key, sourceRange: audio.range, samples: audio.samples, narration: narration)
        }
        loading[key] = task
        let value = await task.value
        loading[key] = nil
        guard let value else { return nil }
        if insertionOrder.count >= 64 { entries.removeValue(forKey: insertionOrder.removeFirst()) }
        insertionOrder.append(key)
        entries[key] = value
        return value
    }
}


extension EditorOverlayTimelineKind {
    /// Kinds whose vertical drag picks another lane (picture layers, audio
    /// rows). Subtitles and region effects live on a single track.
    var changesLaneByDrag: Bool {
        switch self {
        case .video, .sticker, .animation, .audio: true
        case .subtitle, .screenEffect, .mosaic: false
        }
    }
}

/// Precomputed invariant subtitle placement constraints captured once at drag
/// start so every 60–120 Hz drag tick resolves in O(1)/O(log N) instead of
/// re-sorting all subtitles or computing O(K×N) Cartesian products per pixel.
struct EditorSubtitleDragConstraints: Equatable {
    let leadingFloor: TimeInterval
    let trailingCeiling: TimeInterval
    let freeGaps: [ClosedRange<TimeInterval>]
    let groupLower: Double
    let groupUpper: Double
    let mergedBlockedDeltas: [ClosedRange<Double>]

    static func forSingle(
        original: OverlayTiming,
        others: [OverlayTiming],
        duration: TimeInterval
    ) -> Self {
        let sorted = others.sorted { $0.startTime < $1.startTime }
        let floor = sorted.last(where: { $0.endTime <= original.startTime + 0.005 })?.endTime ?? 0
        let ceiling = sorted.first(where: { $0.startTime >= original.endTime - 0.005 })?.startTime ?? duration
        let length = original.duration
        var gaps: [ClosedRange<TimeInterval>] = []
        var cursor: TimeInterval = 0
        for other in sorted {
            if other.startTime - cursor >= length - 0.000_5 { gaps.append(cursor...other.startTime) }
            cursor = max(cursor, other.endTime)
        }
        if duration - cursor >= length - 0.000_5 { gaps.append(cursor...duration) }
        return Self(
            leadingFloor: floor,
            trailingCeiling: ceiling,
            freeGaps: gaps,
            groupLower: 0,
            groupUpper: 0,
            mergedBlockedDeltas: []
        )
    }

    static func forGroup(
        originals: [OverlayTiming],
        subtitles: [OverlayTiming],
        others: [OverlayTiming],
        duration: Double
    ) -> Self {
        guard let first = originals.map(\.startTime).min(),
              let last = originals.map(\.endTime).max() else {
            return Self(leadingFloor: 0, trailingCeiling: duration, freeGaps: [], groupLower: 0, groupUpper: 0, mergedBlockedDeltas: [])
        }
        let lower = -first
        let upper = max(duration - last, lower)
        var blocked: [(Double, Double)] = []
        blocked.reserveCapacity(min(subtitles.count * others.count, 512))
        for moving in subtitles {
            for other in others {
                let a = other.startTime - moving.endTime + 0.000_5
                let b = other.endTime - moving.startTime - 0.000_5
                if a < b, b > lower, a < upper { blocked.append((a, b)) }
            }
        }
        blocked.sort { $0.0 < $1.0 }
        var merged: [ClosedRange<Double>] = []
        for range in blocked {
            if let last = merged.last, range.0 < last.upperBound {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, range.1)
            } else {
                merged.append(range.0...range.1)
            }
        }
        return Self(
            leadingFloor: 0,
            trailingCeiling: duration,
            freeGaps: [],
            groupLower: lower,
            groupUpper: upper,
            mergedBlockedDeltas: merged
        )
    }

    func resolvedGroupDelta(wanted: Double) -> Double {
        let target = min(max(wanted, groupLower), groupUpper)
        // Binary search sorted non-overlapping blocked delta ranges.
        var lo = 0, hi = mergedBlockedDeltas.count
        while lo < hi {
            let mid = (lo + hi) / 2
            let range = mergedBlockedDeltas[mid]
            if target <= range.lowerBound {
                hi = mid
            } else if target >= range.upperBound {
                lo = mid + 1
            } else {
                return [range.lowerBound, range.upperBound]
                    .filter { $0 >= groupLower && $0 <= groupUpper }
                    .min { abs($0 - wanted) < abs($1 - wanted) } ?? 0
            }
        }
        return target
    }

    func resolvedSingle(
        _ proposed: OverlayTiming,
        original: OverlayTiming,
        mode: EditorMotionTimelineEditMode
    ) -> OverlayTiming {
        switch mode {
        case .leading:
            var timing = proposed
            if timing.startTime < leadingFloor {
                timing = OverlayTiming(startTime: leadingFloor, duration: max(proposed.endTime - leadingFloor, 0.1))
            }
            return timing
        case .trailing:
            var timing = proposed
            if timing.endTime > trailingCeiling {
                timing.duration = max(trailingCeiling - timing.startTime, 0.1)
            }
            return timing
        case .move:
            let length = proposed.duration
            guard !freeGaps.isEmpty else { return original }
            let wanted = proposed.startTime
            var best = original.startTime
            var bestDistance = TimeInterval.infinity
            for gap in freeGaps {
                let start = min(max(wanted, gap.lowerBound), gap.upperBound - length)
                let distance = abs(start - wanted)
                if distance < bestDistance { best = start; bestDistance = distance }
            }
            return OverlayTiming(startTime: best, duration: length)
        }
    }
}

/// The subtitle lane is one track: lines never overlap. A moved line lands
/// in the free gap nearest to where it was dropped; a trimmed edge stops at
/// its neighbour.
enum EditorSubtitleTrackPlacement {
    /// Translate the group together into the closest available position.
    /// Forbidden deltas are the collisions with unselected cues.
    static func groupDelta(wanted: Double, originals: [OverlayTiming], subtitles: [OverlayTiming],
                           others: [OverlayTiming], duration: Double) -> Double {
        guard let first = originals.map(\.startTime).min(), let last = originals.map(\.endTime).max() else { return 0 }
        let lower = -first, upper = max(duration - last, lower)
        let target = min(max(wanted, lower), upper)
        var blocked: [(Double, Double)] = []
        for moving in subtitles {
            for other in others {
                let a = other.startTime - moving.endTime + 0.000_5
                let b = other.endTime - moving.startTime - 0.000_5
                if a < b, b > lower, a < upper { blocked.append((a, b)) }
            }
        }
        blocked.sort { $0.0 < $1.0 }
        // Merge overlapping forbidden ranges once; avoid comparing every
        // candidate with every collision on each frame of a large selection.
        var merged: [(Double, Double)] = []
        for range in blocked {
            if let last = merged.last, range.0 < last.1 {
                merged[merged.count - 1].1 = max(last.1, range.1)
            } else {
                merged.append(range)
            }
        }
        guard let collision = merged.first(where: { target > $0.0 && target < $0.1 }) else { return target }
        return [collision.0, collision.1].filter { $0 >= lower && $0 <= upper }
            .min { abs($0 - wanted) < abs($1 - wanted) } ?? 0
    }

    static func resolve(
        _ proposed: OverlayTiming,
        original: OverlayTiming,
        mode: EditorMotionTimelineEditMode,
        others: [OverlayTiming],
        duration: TimeInterval
    ) -> OverlayTiming {
        let sorted = others.sorted { $0.startTime < $1.startTime }
        switch mode {
        case .leading:
            let floor = sorted.last(where: { $0.endTime <= original.startTime + 0.005 })?.endTime ?? 0
            var timing = proposed
            if timing.startTime < floor {
                timing = OverlayTiming(startTime: floor, duration: max(proposed.endTime - floor, 0.1))
            }
            return timing
        case .trailing:
            let ceiling = sorted.first(where: { $0.startTime >= original.endTime - 0.005 })?.startTime ?? duration
            var timing = proposed
            if timing.endTime > ceiling {
                timing.duration = max(ceiling - timing.startTime, 0.1)
            }
            return timing
        case .move:
            let length = proposed.duration
            // Free gaps between the other lines, in output time.
            var gaps: [ClosedRange<TimeInterval>] = []
            var cursor: TimeInterval = 0
            for other in sorted {
                if other.startTime - cursor >= length - 0.000_5 { gaps.append(cursor...other.startTime) }
                cursor = max(cursor, other.endTime)
            }
            if duration - cursor >= length - 0.000_5 { gaps.append(cursor...duration) }
            guard !gaps.isEmpty else { return original }
            let wanted = proposed.startTime
            var best = original.startTime
            var bestDistance = TimeInterval.infinity
            for gap in gaps {
                let start = min(max(wanted, gap.lowerBound), gap.upperBound - length)
                let distance = abs(start - wanted)
                if distance < bestDistance { best = start; bestDistance = distance }
            }
            return OverlayTiming(startTime: best, duration: length)
        }
    }
}


/// Document pitch includes both gutters. Every pointer action, AI mark,
/// and layer uses this same geometry at the current panel density.
enum TimelineRowMetrics {
    // The picture and sound rows need room for two pieces of information.
    // Keep the same pitch for every overlapping row of one lane.
    static func pitch(for lane: TimelineLane, contents: Set<EditorTimelineHue>) -> CGFloat {
        switch lane {
        case .subtitles: 42
        case .titles: 41
        case .layer: contents.contains(.overlay) || contents.contains(.picture) ? 50 : 41
        case .audio: contents == [.soundEffect] ? 41 : 52
        case .screenEffects, .effects: 38
        case .groupHeader, .moreLayers: 28
        }
    }

    static func inset(for pitch: CGFloat) -> CGFloat { min(5, pitch / 8) }
}
