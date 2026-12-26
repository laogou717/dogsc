import RecorderCore
import SwiftUI

/// A small quiet glyph button in the ruler row's label cell.
private struct TimelineHeaderIconLabel: View {
    let kind: TimelineGlyph.Kind
    var isPresented = false
    @State private var isHovered = false

    var body: some View {
        TimelineGlyph(kind: kind, size: 14)
            .foregroundStyle(isHovered || isPresented ? EditorTheme.primaryText : EditorTheme.tertiaryText)
            .frame(width: 22, height: 22)
            .background(
                EditorTheme.chrome(isPresented ? EditorStateWash.open : isHovered ? EditorStateWash.hover : 0),
                in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
            .appKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
            .onHover { isHovered = $0 }
            .animation(SpringMotion.micro, value: isHovered)
    }
}

/// One row of the track menu (mockup `.mi`): lane glyph in its hue, the
/// name, a grey count and a check. Hover fills the row with the accent.
private struct TimelineTrackMenuRow: View {
    let title: String
    let symbol: TimelineGlyph.Kind
    let hue: Color
    let count: Int
    let isOn: Bool
    let isEnabled: Bool
    let help: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        let lit = isHovered && isEnabled
        Button(action: action) {
            HStack(spacing: 9) {
                TimelineGlyph(kind: symbol, size: 14)
                    .foregroundStyle(lit ? EditorTheme.onAccentFill : hue)
                    .frame(width: 16, height: 16)
                    .saturation(isEnabled ? 1 : 0)
                Text(appLocalized(title))
                    .font(.appUI(size: 13))
                    .foregroundStyle(lit ? EditorTheme.onAccentFill : EditorTheme.primaryText)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if count > 0 {
                    Text("\(count)")
                        .font(.appUI(size: 11.5, design: .monospaced))
                        .foregroundStyle(lit ? EditorTheme.onAccentFill.opacity(0.85) : EditorTheme.tertiaryText)
                        .fixedSize()
                }
                TimelineGlyph(kind: .check, size: 13)
                    .foregroundStyle(lit ? EditorTheme.onAccentFill : EditorTheme.secondaryText)
                    .opacity(isOn ? 1 : 0)
                    .frame(width: 14)
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: EditorInterfaceRadius.compact, style: .continuous)
                    .fill(lit ? EditorTheme.accent : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.42)
        .disabled(!isEnabled)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(String(format: appLocalized("%@轨道"), appLocalized(title)))
        .accessibilityValue(appLocalized(isOn ? "轨道状态 · 显示" : "轨道状态 · 隐藏"))
        .accessibilityAddTraits(.isToggle)
    }
}

extension EditorTimelineView {

    /// The ruler row's label cell: one quiet layers glyph that opens the
    /// track menu, and a tiny collapse glyph at the far edge.
    var timelineTrackManager: some View {
        HStack(spacing: 0) {
            if timelineLabelsCollapsed {
                Button {
                    timelineLabelsCollapsed = false
                } label: {
                    TimelineHeaderIconLabel(kind: .right)
                }
                .buttonStyle(.plain)
                .help(appLocalized("展开轨道名称"))
                .accessibilityLabel(appLocalized("展开轨道名称"))
                .frame(maxWidth: .infinity)
            } else {
                trackManagerButton
                Spacer(minLength: 0)
                Button {
                    isTimelineTrackManagerPresented = false
                    timelineLabelsCollapsed = true
                } label: {
                    TimelineHeaderIconLabel(kind: .left)
                }
                .buttonStyle(.plain)
                .help(appLocalized("收起轨道名称"))
                .accessibilityLabel(appLocalized("收起轨道名称"))
            }
        }
        // Centre the 22 pt glyph button on the lane icon column below.
        .padding(.leading, EditorTimelineLabelMetrics.inset - (22 - EditorTimelineLabelMetrics.icon) / 2)
        .padding(.trailing, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var trackManagerButton: some View {
        Button {
            isTimelineTrackManagerPresented.toggle()
        } label: {
            HStack(spacing: 3) {
                TimelineHeaderIconLabel(kind: .stack, isPresented: isTimelineTrackManagerPresented)
                Text(appLocalized("轨道"))
                    .font(.appUI(size: 11.5, weight: .medium))
                    .foregroundStyle(EditorTheme.secondaryText)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .editorPopoverKeyboardEntry {
            isTimelineTrackManagerPresented = true
        }
        .editorPopover(
            isPresented: $isTimelineTrackManagerPresented,
            arrowEdge: .leading, animatesEntrance: true
        ) {
            timelineTrackVisibilityPanel
        }
        .help(appLocalized("显示轨道"))
        .accessibilityLabel(appLocalized("显示轨道"))
        .accessibilityValue(String(format: appLocalized("%d 条显示"), visibleOptionalTrackCount))
    }

    private var visibleOptionalTrackCount: Int {
        var count = showsKeyboardRow ? 1 : 0
        if visibleTracks.contains(.zoom) { count += 1 }
        if visibleTracks.contains(.screenMotion) { count += 1 }
        if visibleTracks.contains(.cameraMotion) { count += 1 }
        if !visibleTracks.intersection(.overlays).isEmpty, postLaneClipCount(.effects) > 0 { count += 1 }
        count += TimelinePostLane.allCases.filter {
            $0 != .effects && postLaneClipCount($0) > 0 && !isPostLaneHidden($0)
        }.count
        return count
    }

    // A temporarily offline camera must not strand existing motion clips.
    private var cameraTrackAvailable: Bool {
        !editorStore.previewProject.timeline.cameraMotionClips.isEmpty || mediaSession.hasCameraVideo
    }

    /// True when some available lane is hidden, so "全部显示" has work to do.
    private var hasHiddenAvailableTrack: Bool {
        if keyboardRowAvailable && !showsKeyboardRow { return true }
        if motionGroupFolded || upperLanes.contains(.groupHeader(.layers))
            || lowerLanes.contains(.groupHeader(.audio)) || lowerLanes.contains(.groupHeader(.effects)) { return true }
        let tl = editorStore.previewProject.timeline
        if !visibleTracks.contains(.zoom) { return true }
        if !visibleTracks.contains(.screenMotion) { return true }
        if cameraTrackAvailable, !visibleTracks.contains(.cameraMotion) { return true }
        if (!tl.mosaicClips.isEmpty || !tl.screenEffectClips.isEmpty), visibleTracks.intersection(.overlays).isEmpty { return true }
        return TimelinePostLane.allCases.contains {
            $0 != .effects && postLaneClipCount($0) > 0 && isPostLaneHidden($0)
        }
    }

    private func showAllTimelineTracks() {
        cancelActiveTimelineGesture()
        let tl = editorStore.previewProject.timeline
        withAnimation(SpringMotion.settle) {
            collapsedTimelineGroupsRaw = ""
            if keyboardRowAvailable { editorStore.showsKeyboardTrack = true }
            visibleTracks.insert(.zoom)
            visibleTracks.insert(.screenMotion)
            if cameraTrackAvailable { visibleTracks.insert(.cameraMotion) }
            if (!tl.mosaicClips.isEmpty || !tl.screenEffectClips.isEmpty) { visibleTracks.formUnion(.overlays) }
        }
        for lane in TimelinePostLane.allCases where lane != .effects && postLaneClipCount(lane) > 0 {
            setPostLane(lane, visible: true)
        }
    }

    /// The track menu in the editor's menu grammar (mockup `.menu`/`.mi`):
    /// a short title, 30 pt rows, a check for each shown lane.
    private var timelineTrackVisibilityPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("显示轨道")
                .font(.appUI(size: 11.5, weight: .medium))
                .foregroundStyle(EditorTheme.tertiaryText)
                .padding(.horizontal, 8)
                .frame(height: 26, alignment: .leading)
                .help(appLocalized("隐藏只收起编辑区，不会停用效果"))

            if keyboardRowAvailable {
                TimelineTrackMenuRow(title: "按键", symbol: .keyboard, hue: EditorTheme.secondaryText,
                    count: keyboardRowClips.count, isOn: showsKeyboardRow, isEnabled: true,
                    help: appLocalized("选中提示后可拖动两端，或用 Q、W 修剪，S 分割，D 删除。")) {
                        cancelActiveTimelineGesture()
                        editorStore.showsKeyboardTrack.toggle()
                    }
            }
            timelineTrackVisibilityRow(
                "运镜", hue: .zoom, track: .zoom,
                clipCount: editorStore.previewProject.zoomAnimations.count
            )
            timelineTrackVisibilityRow(
                "屏幕 3D", hue: .motion3D, track: .screenMotion,
                clipCount: editorStore.previewProject.timeline.screenMotionClips.count
            )
            timelineTrackVisibilityRow(
                "镜头", hue: .cameraMotion, track: .cameraMotion,
                clipCount: editorStore.previewProject.timeline.cameraMotionClips.count,
                isEnabled: cameraTrackAvailable,
                disabledDetail: "无摄像头素材"
            )
            timelineTrackVisibilityRow(
                "画面效果", hue: .region, track: .overlays,
                clipCount: postLaneClipCount(.effects),
                isEnabled: postLaneClipCount(.effects) > 0,
                disabledDetail: "添加后自动出现"
            )
            ForEach(TimelinePostLane.allCases.filter { $0 != .effects }, id: \.self) { lane in
                postLaneVisibilityRow(lane)
            }

            Rectangle()
                .fill(EditorTheme.hairline)
                .frame(height: 0.5)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            TimelineTrackMenuRow(
                title: "全部显示", symbol: .eye, hue: EditorTheme.secondaryText,
                count: 0, isOn: false, isEnabled: hasHiddenAvailableTrack,
                help: appLocalized("显示所有有内容的轨道"),
                action: showAllTimelineTracks
            )
            if !editorStore.trackLocks.tracks.isEmpty {
                TimelineTrackMenuRow(
                    title: "全部解锁", symbol: .unlocked, hue: EditorTheme.secondaryText,
                    count: editorStore.trackLocks.tracks.count, isOn: false, isEnabled: true,
                    help: appLocalized("解锁本次剪辑中锁定的所有轨道"),
                    action: { editorStore.trackLocks.unlockAll() }
                )
            }
        }
        .padding(5)
        .frame(width: 240)
        .animation(SpringMotion.micro, value: visibleTracks)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(appLocalized("显示轨道"))
    }

    func timelineTrackVisibilityRow(
        _ title: String,
        hue: EditorTimelineHue,
        track: EditorTimelineTrackVisibility,
        clipCount: Int,
        isEnabled: Bool = true,
        disabledDetail: String? = nil
    ) -> some View {
        // An unavailable row reads as off, never as a switched-on placeholder.
        let isVisible = isEnabled && (track == .overlays
            ? !visibleTracks.intersection(.overlays).isEmpty
            : visibleTracks.contains(track))
        let localizedTitle = appLocalized(title)
        return TimelineTrackMenuRow(
            title: title, symbol: hue.glyph, hue: hue.solid, count: clipCount,
            isOn: isVisible, isEnabled: isEnabled,
            help: isEnabled
                ? String(
                    format: appLocalized("%@；隐藏不会停用效果"),
                    String(format: appLocalized(isVisible ? "隐藏“%@”轨道" : "显示“%@”轨道"), localizedTitle)
                )
                : appLocalized(disabledDetail ?? "当前不可用"),
            action: { setTimelineTrack(track, visible: !isVisible) }
        )
    }

    /// Same row grammar for the added-material lanes; a lane with nothing on
    /// it never takes space, whatever its check says.
    func postLaneVisibilityRow(_ lane: TimelinePostLane) -> some View {
        let count = postLaneClipCount(lane)
        let available = count > 0
        let visible = available && !isPostLaneHidden(lane)
        let title = lane == .layers ? "叠加" : lane.title
        let localizedTitle = appLocalized(title)
        let tone = EditorTimelineHue.forLane(.groupHeader(lane))
        return TimelineTrackMenuRow(
            title: title, symbol: lane == .layers ? .stack : tone.glyph, hue: tone.solid, count: count,
            isOn: visible, isEnabled: available,
            help: available
                ? String(format: appLocalized(visible ? "隐藏“%@”轨道" : "显示“%@”轨道"), localizedTitle)
                : appLocalized("添加后自动出现"),
            action: { setPostLane(lane, visible: !visible) }
        )
    }

    /// Audio and layer rows have their own commands. Keep the same two
    /// trailing columns for every lock and visibility / sound control.
    @ViewBuilder
    func postLaneLabel(_ lane: TimelineLane) -> some View {
        switch lane {
        case let .groupHeader(group):
            laneGroupLabel(group)
                .transition(.timelineLane)
        case .moreLayers:
            moreLayersLabel(lane)
                .transition(.timelineLane)
        default:
            let hue = laneHue(lane)
            let isFirst = lane == upperLanes.first || (lane.group == .effects && lane == lowerLanes.first) ||
                (lane.group == .audio && lane == audioLanes.first.map(TimelineLane.audio))
            let canFold = isFirst && lane.group != .subtitles && !timelineMediaDragActive
            let reorder = lane.group == .layers && visualLayers.count > 1
            let hide: (() -> Void)? = switch lane {
            case .subtitles: { setPostLane(.subtitles, visible: false) }
            case .screenEffects, .effects: { setTimelineTrack(.overlays, visible: false) }
            case .layer where !reorder, .titles where !reorder: { setPostLane(lane.visibilityGroup, visible: false) }
            default: nil
            }
            EditorTimelineLaneLabel(title: laneTitle(lane), symbol: hue.glyph, tint: hue.solid,
                                    onHide: hide, collapsed: timelineLabelsCollapsed,
                                    fold: canFold ? { toggleLaneGroup(lane.group) } : nil,
                                    lock: TimelineTrackLock(lane).map(lockBinding),
                                    reservesMenu: reorder || lane.group == .audio)
                .frame(height: laneHeight(lane))
                .overlay(alignment: .trailing) {
                    if !timelineLabelsCollapsed {
                        laneControls(lane, reorder: reorder)
                            .padding(.trailing, 5)
                    }
                }
                .transition(.timelineLane)
                .contextMenu { clearLaneMenu(lane) }
        }
    }

    @ViewBuilder
    private func laneControls(_ lane: TimelineLane, reorder: Bool) -> some View {
        switch lane {
        case let .layer(layer) where reorder, let .titles(layer) where reorder:
            TimelineLaneMenu(symbol: .eye, hint: "图层顺序与显示") {
                if laneSummary.rows(forLayer: layer).count > 1 {
                    Text(appLocalized("标题与叠加会一起调整层级"))
                }
                Button(appLocalized("移到上一层（显示在前面）")) { moveLayer(layer, toward: 1) }
                    .disabled(layer == visualLayers.first)
                Button(appLocalized("移到下一层（显示在后面）")) { moveLayer(layer, toward: -1) }
                    .disabled(layer == visualLayers.last)
                Divider()
                Button(appLocalized(lane.visibilityGroup == .titles ? "隐藏标题轨道" : "隐藏叠加轨道组")) {
                    setPostLane(lane.visibilityGroup, visible: false)
                }
            }
        case let .audio(index):
            let muted = laneSummary.contents[lane] != nil && !laneSummary.audibleLanes.contains(index)
            TimelineLaneMenu(symbol: muted ? .mute : .sound, hint: "音轨声音与显示") {
                // Batch changes are explicit. Opening or hiding a lane must
                // never modify the user's mix.
                Button(appLocalized(muted ? "取消本轨所有片段的静音" : "将本轨所有片段静音")) {
                    do { try editorStore.setTimelineAudioLane(index, muted: !muted) }
                    catch { onError(error.localizedDescription) }
                }
                .disabled(editorStore.trackLocks.tracks.contains(.audio(index)))
                Divider()
                Button(appLocalized("隐藏音频轨道组")) { setPostLane(.audio, visible: false) }
            }
        default:
            EmptyView()
        }
    }

    /// Right-click a track name to remove everything on that track at once —
    /// one undo step, so a batch of unwanted clips is never deleted one by one.
    @ViewBuilder
    func clearLaneMenu(_ lane: TimelineLane) -> some View {
        let count = overlayTimelineClips.filter(lane.contains).count
        Button(String(format: appLocalized("删除此轨道上的全部内容（%lld）"), Int64(count)), role: .destructive) {
            clearLane(lane)
        }
        .disabled(count == 0)
    }

    func clearLane(_ lane: TimelineLane) {
        cancelActiveTimelineGesture()
        let ids = Set(overlayTimelineClips.filter(lane.contains).map(\.id))
        guard !ids.isEmpty else { return }
        var timeline = editorStore.project.timeline
        timeline.subtitleCues.removeAll { ids.contains($0.id) }
        timeline.screenEffectClips.removeAll { ids.contains($0.id) }
        timeline.mosaicClips.removeAll { ids.contains($0.id) }
        timeline.stickerClips.removeAll { ids.contains($0.id) }
        timeline.animationClips.removeAll { ids.contains($0.id) }
        timeline.videoClips.removeAll { ids.contains($0.id) }
        timeline.audioClips.removeAll { ids.contains($0.id) }
        commitLaneClear(timeline, actionName: String(format: appLocalized("清空%@轨道"), appLocalized(laneTitle(lane))))
    }

    @ViewBuilder
    func clearMotionTrackMenu(_ track: EditorTimelineTrackVisibility) -> some View {
        let count: Int = switch track {
        case .zoom: editorStore.project.zoomAnimations.count
        case .screenMotion: editorStore.project.timeline.screenMotionClips.count
        case .cameraMotion: editorStore.project.timeline.cameraMotionClips.count
        default: 0
        }
        Button(String(format: appLocalized("删除此轨道上的全部内容（%lld）"), Int64(count)), role: .destructive) {
            cancelActiveTimelineGesture()
            var timeline = editorStore.project.timeline
            let name: String
            switch track {
            case .zoom: timeline.zoomClips.removeAll(); name = "缩放"
            case .screenMotion: timeline.screenMotionClips.removeAll(); name = "屏幕 3D"
            case .cameraMotion: timeline.cameraMotionClips.removeAll(); name = "摄像运动"
            default: return
            }
            commitLaneClear(timeline, actionName: String(format: appLocalized("清空%@轨道"), appLocalized(name)))
        }
        .disabled(count == 0)
    }

    private func commitLaneClear(_ timeline: ProjectTimeline, actionName: String) {
        do {
            try editorStore.replaceTimeline(with: timeline, actionName: actionName)
            editorStore.selection = .canvas
            multiSelection.removeAll()
        } catch {
            onError(error.localizedDescription)
        }
    }

    func lockBinding(for track: TimelineTrackLock) -> Binding<Bool> {
        Binding {
            editorStore.trackLocks.tracks.contains(track)
        } set: { locked in
            guard !editorStore.cropPresentation.isActive,
                  locked != editorStore.trackLocks.tracks.contains(track) else { return }
            do {
                try editorStore.commitInteraction()
                editorStore.trackLocks.toggle(track)
            } catch { onError(error.localizedDescription) }
        }
    }

    func optionalTimelineLabel(
        _ title: String,
        tint: Color,
        height: CGFloat,
        track: EditorTimelineTrackVisibility
    ) -> some View {
        let symbol: TimelineGlyph.Kind = switch track {
        case .zoom: .zoom
        case .screenMotion: .cube
        case .cameraMotion: .video
        default: .stack
        }
        let count: Int? = switch track {
        case .zoom: editorStore.project.zoomAnimations.count
        case .screenMotion: editorStore.project.timeline.screenMotionClips.count
        case .cameraMotion: editorStore.project.timeline.cameraMotionClips.count
        default: nil
        }
        let protection: TimelineTrackLock? = switch track {
        case .zoom: .zoom
        case .screenMotion: .screenMotion
        case .cameraMotion: .cameraMotion
        default: nil
        }
        return EditorTimelineLaneLabel(title: title, symbol: symbol, tint: tint, onHide: {
            setTimelineTrack(track, visible: false)
        }, collapsed: timelineLabelsCollapsed, count: count,
           fold: firstFoldableMotionTrack == track ? { toggleTrackGroup(key: Self.motionGroupKey) } : nil,
           lock: protection.map(lockBinding))
        .frame(height: height)
        .transition(.timelineLane)
        .contextMenu { if track != .overlays { clearMotionTrackMenu(track) } }
        .accessibilityElement(children: .contain)
    }

    func setTimelineTrack(
        _ track: EditorTimelineTrackVisibility,
        visible: Bool
    ) {
        cancelActiveTimelineGesture()
        // Labels and lanes open and close together on one spring.
        withAnimation(SpringMotion.settle) {
            if visible {
                collapsedTimelineGroupsRaw = collapsedLaneGroups.subtracting([Self.motionGroupKey]).sorted().joined(separator: ",")
                visibleTracks.insert(track)
            } else {
                visibleTracks.remove(track)
            }
        }
    }
}

extension EditorStore {
    func setTimelineAudioLane(_ lane: Int, muted: Bool) throws {
        try commitInteraction()
        var timeline = project.timeline
        for index in timeline.audioClips.indices where timeline.audioClips[index].lane == lane {
            timeline.audioClips[index].isMuted = muted
        }
        try replaceTimeline(with: timeline, actionName: appLocalized(muted ? "将本轨所有片段静音" : "取消本轨所有片段的静音"))
    }
}

private struct TimelineLaneMenu<Content: View>: View {
    let symbol: TimelineGlyph.Kind
    let hint: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        Menu(content: content) {
            TimelineGlyph(kind: symbol, size: 15)
                .foregroundStyle(EditorTheme.secondaryText)
                .frame(width: 20, height: 22)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .fixedSize()
        .help(appLocalized(hint))
        .accessibilityLabel(appLocalized(hint))
    }
}
