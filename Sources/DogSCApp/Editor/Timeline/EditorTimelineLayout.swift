import AVFoundation
import AppKit
import RecorderCore
import SwiftUI

fileprivate struct EditorTimelineControlButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> Body {
        Body(configuration: configuration)
    }

    fileprivate struct Body: View {
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false
        let configuration: Configuration

        var body: some View {
            configuration.label
                .opacity(isEnabled ? 1 : 0.30)
                .background(
                    backgroundColor,
                    in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
                .onHover { isHovered = $0 }
                .animation(SpringMotion.micro, value: isHovered)
        }

        private var backgroundColor: Color {
            guard isEnabled else { return .clear }
            if configuration.isPressed { return EditorTheme.chrome(EditorStateWash.pressed) }
            if isHovered { return EditorTheme.chrome(EditorStateWash.hover) }
            return .clear
        }
    }
}

extension EditorTimelineView {
    enum TimelineLaneFocus: Equatable {
        case primary
        case cameraSync
        case zoom
        case screenMotion
        case cameraMotion
        case overlays
    }

    var focusedTimelineLane: TimelineLaneFocus? {
        if selectedCameraSyncAnchorID != nil { return .cameraSync }
        switch editorStore.selection {
        case .primarySegment:
            return .primary
        case .zoomTrack, .zoom:
            return .zoom
        case .screenMotionTrack, .screenMotion:
            return .screenMotion
        case .cameraMotion:
            return .cameraMotion
        case .mosaic, .sticker:
            return .overlays
        default:
            return nil
        }
    }

    func timelineLaneSurface(
        isFocused: Bool
    ) -> some View {
        // A neutral lift: lane colour is an accent, never a full-row wash.
        EditorTheme.chrome(isFocused ? 0.025 : 0)
            .allowsHitTesting(false)
    }

    /// 传输条按用户任务分区：播放 / 剪辑 / 视图状态 / 缩放，
    /// 不按“一次性按钮还是开关”这种实现形态分组。
    private func timelineCapsule<Content: View>(
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        HStack(spacing: 2) { content() }
            .fixedSize(horizontal: true, vertical: false)
            .frame(height: 32)
    }

    private func timelineToggleInk(_ isOn: Bool) -> Color {
        isOn ? EditorTheme.accent : EditorTheme.secondaryText
    }

    func timelineControls() -> some View {
        let maximumTimelineZoom = EditorTimelineZoomPolicy.maximum
        let zoomSliderPosition = Binding<Double>(
            get: {
                let clampedZoom = min(max(timelineZoom, 1), maximumTimelineZoom)
                return log(clampedZoom) / log(maximumTimelineZoom)
            },
            set: { position in
                let clampedPosition = min(max(position, 0), 1)
                timelineZoomInputCoalescer.enqueue(
                    targetZoom: pow(maximumTimelineZoom, clampedPosition),
                    pointerViewportX: nil
                ) { targetZoom, pointerViewportX in
                    zoomTimeline(
                        to: targetZoom,
                        pointerViewportX: pointerViewportX
                    )
                }
            }
        )

        return HStack(spacing: 4) {
                timelineToolPicker

                timelineCapsule {
                    Button {
                        editorStore.prepareForUserUndoOrRedo()
                        undoManager?.undo()
                    } label: {
                        AppLineIcon(kind: .undo, size: 16)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(EditorTimelineControlButtonStyle())
                    .foregroundStyle(EditorTheme.secondaryText)
                    .help(appLocalized("撤销（⌘Z）"))
                    .accessibilityLabel(appLocalized("撤销"))
                    .accessibilityIdentifier("editor.timeline.undo")

                    Button {
                        _ = removeCurrentTimelineSelection()
                    } label: {
                        AppLineIcon(kind: .trash, size: 16)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(EditorTimelineControlButtonStyle())
                    .foregroundStyle(EditorTheme.secondaryText)
                    .disabled(!canRemoveCurrentTimelineSelection)
                    .help(currentTimelineDeleteHelp)
                    .accessibilityLabel(appLocalized(currentTimelineDeleteAccessibilityLabel))
                    .accessibilityIdentifier("editor.timeline.primary.delete")

                    Button {
                        freezeAtPlayhead()
                    } label: {
                        AppLineIcon(kind: .freezeFrame, size: 16)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(EditorTimelineControlButtonStyle())
                    .foregroundStyle(EditorTheme.secondaryText)
                    .disabled(!canFreezeAtPlayhead)
                    .help(appLocalized("在播放头位置添加定格画面"))
                    .accessibilityLabel(appLocalized("定格"))
                    .accessibilityIdentifier("editor.timeline.freeze")

                    recordingMarkerMenu
                }

                Spacer(minLength: 12)

            HStack(spacing: 4) {
                timelineDisplayModePicker

                timelineBarButton("吸附", icon: .magnet, isOn: isSnappingEnabled) {
                    isSnappingEnabled.toggle()
                }
                .help(appLocalized(isSnappingEnabled
                    ? "吸附播放头、相邻片段边缘和字幕起止；按住 ⌘ 拖动临时关闭"
                    : "吸附已关闭，点击开启"))
                .accessibilityLabel("时间线吸附")
                .accessibilityValue(appLocalized(isSnappingEnabled ? "开关状态 · 开启" : "开关状态 · 关闭"))

                timelineBarButton("扫视", icon: .eye, isOn: isHoverPreviewEnabled) {
                    isHoverPreviewEnabled.toggle()
                    hoverPreviewGate.isEnabled = isHoverPreviewEnabled
                    if !isHoverPreviewEnabled {
                        setTimelineHoverLocation(nil)
                        playbackController.endHoverPreview()
                    }
                }
                .help(appLocalized(isHoverPreviewEnabled
                    ? "扫视已开启：指针扫过时间线即在画布显示该帧，S/Q/W 作用于指针位置"
                    : "扫视：开启后指针扫过时间线即在画布显示该帧"))
                .accessibilityLabel("时间线悬浮预览")
                .accessibilityValue(appLocalized(isHoverPreviewEnabled ? "开关状态 · 开启" : "开关状态 · 关闭"))
                .accessibilityIdentifier("editor.timeline.hover-preview-toggle")

                timelineBarButton("适应", icon: .fit, isOn: false) {
                    timelineZoomInputCoalescer.cancel()
                    zoomTimeline(to: 1, pointerViewportX: nil)
                }
                .disabled(timelineZoom <= 1.01)
                .help("适应窗口：显示完整时间线")
                .accessibilityLabel("显示完整时间线")
                .accessibilityIdentifier("editor.timeline.zoom-to-fit")

                timelineCapsule {
                    Button { enqueueTimelineZoom(scaleBy: 1 / 1.5) } label: {
                        AppLineIcon(kind: .minus, size: 14).frame(width: 28, height: 28)
                    }
                    .buttonStyle(EditorTimelineControlButtonStyle())
                    .foregroundStyle(EditorTheme.secondaryText)
                    .disabled(timelineZoom <= EditorTimelineZoomPolicy.minimum)
                    .help(timelineZoom <= EditorTimelineZoomPolicy.minimum
                        ? appLocalized("已显示完整时间线")
                        : appLocalized("缩小时间线，显示更多内容"))
                    .accessibilityLabel("缩小时间线")
                    EditorSlider(value: zoomSliderPosition, range: 0...1, showsFloatingValue: false, onEditingChanged: { editing in
                        if !editing { timelineZoomInputCoalescer.flush() }
                    })
                        .frame(width: layout.compactTimelineControls ? 64 : 96)
                        .help("向左显示更多内容，向右放大查看细节")
                        .accessibilityLabel("时间线缩放")
                        .accessibilityValue("\(Int((timelineZoom * 100).rounded()))%")
                    Button { enqueueTimelineZoom(scaleBy: 1.5) } label: {
                        AppLineIcon(kind: .plus, size: 14).frame(width: 28, height: 28)
                    }
                    .buttonStyle(EditorTimelineControlButtonStyle())
                    .foregroundStyle(EditorTheme.secondaryText)
                    .disabled(timelineZoom >= maximumTimelineZoom)
                    .help(timelineZoom >= maximumTimelineZoom
                        ? appLocalized("已达到最大缩放")
                        : appLocalized("放大时间线，精确查看片段"))
                    .accessibilityLabel("放大时间线")
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: timelineControlsHeight)
    }




    /// Mockup `.tb`: a flat 28pt key, 12.5pt label beside a 16pt glyph. An
    /// engaged toggle is told by its accent ink alone.
    private func timelineBarButton(
        _ title: String,
        icon: AppLineIcon.Kind,
        isOn: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                AppLineIcon(kind: icon, size: 16)
                if !layout.iconOnlyTimelineControls {
                    Text(appLocalized(title)).lineLimit(1).fixedSize()
                }
            }
            .font(.appUI(size: 12.5, weight: .medium))
            .foregroundStyle(timelineToggleInk(isOn))
            .padding(.horizontal, layout.iconOnlyTimelineControls ? 6 : 9)
            .frame(minWidth: 28)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(EditorTimelineControlButtonStyle())
    }

    /// Mockup `.seg`: a 2pt well (fill) with a raised thumb for the choice.
    private func timelineSegment<Option: Equatable>(
        _ options: [(title: String, icon: AppLineIcon.Kind, value: Option, help: String, id: String)],
        selection: Option,
        namespaceID: String,
        select: @escaping (Option) -> Void
    ) -> some View {
        HStack(spacing: 0) {
            ForEach(options.indices, id: \.self) { index in
                let option = options[index]
                let selected = option.value == selection
                Button {
                    guard !selected else { return }
                    select(option.value)
                } label: {
                    HStack(spacing: 6) {
                        AppLineIcon(kind: option.icon, size: 16)
                        if !layout.iconOnlyTimelineControls {
                            Text(appLocalized(option.title)).lineLimit(1).fixedSize()
                        }
                    }
                    .font(.appUI(size: 13, weight: .medium))
                    .foregroundStyle(selected ? EditorTheme.primaryText : EditorTheme.secondaryText)
                    .padding(.horizontal, layout.iconOnlyTimelineControls ? 6 : 10)
                    .frame(minWidth: 28)
                    .frame(height: 28)
                    .contentShape(Rectangle())
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(EditorTheme.segmentThumb)
                                .shadow(color: .black.opacity(0.08), radius: 1, y: 1)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(EditorTheme.chrome(0.075), lineWidth: 0.5)
                                )
                                .matchedGeometryEffect(id: namespaceID, in: displayModeSelection)
                        }
                    }
                }
                .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 7, showsHover: !selected))
                .help(appLocalized(option.help))
                .accessibilityLabel(appLocalized(option.title))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier(option.id)
            }
        }
        .padding(2)
        .fixedSize()
        .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    /// 选择 (A) / 切割 (B). Cut splits the clip under the click, then the
    /// tool stays until A or Esc.
    private var timelineToolPicker: some View {
        timelineSegment(
            [
                (title: "选择", icon: .select, value: EditorTimelineTool.select,
                 help: "选择（A）：点选、拖动移动、拖两端修剪", id: "editor.timeline.tool.select"),
                (title: "切割", icon: .scissors, value: EditorTimelineTool.cut,
                 help: "切割（B）：点哪切哪，可以连续切；按 A 或 Esc 回到选择", id: "editor.timeline.tool.cut"),
            ],
            selection: timelineTool,
            namespaceID: "timeline-tool"
        ) { tool in
            setTimelineTool(tool)
        }
        .accessibilityLabel(appLocalized("时间线工具"))
    }

    private var timelineDisplayModePicker: some View {
        timelineSegment(
            [
                (title: "画面", icon: .image, value: false,
                 help: "片段显示画面缩略图与波形", id: "editor.timeline.display.film"),
                (title: "波形", icon: .waveform, value: true,
                 help: "片段显示放大的音频波形", id: "editor.timeline.display.waveform"),
            ],
            selection: usesWaveformClips,
            namespaceID: "display-mode"
        ) { waveform in
            if gestureOwnership.activeIntent != nil || editorStore.interaction != nil {
                cancelActiveTimelineGesture()
            }
            withAnimation(SpringMotion.standard) { usesWaveformClips = waveform }
        }
        .accessibilityLabel("片段显示方式")
    }

    var timelineLabels: some View {
        VStack(spacing: 0) {
            timelineTrackManager
                .frame(height: timelineRulerHeight)
                .timelineRowDivider(strong: true)
            ForEach(upperLanes, id: \.self) { lane in postLaneLabel(lane) }
                .transaction { $0.animation = nil }
            VStack(spacing: 0) {
                timelineLabel("主轨道", symbol: "film.fill", tint: EditorConsole.Track.primary.stroke,
                    height: primaryTimelineHeight, emphasized: true)
            }
            .mainTrackHairlines()
            if showsCameraSyncTimeline {
                timelineLabel(
                    "摄像同步",
                    symbol: "waveform.path.ecg",
                    tint: EditorConsole.Track.cameraSync.stroke,
                    height: cameraSyncTimelineHeight)
                .transition(.timelineLane)
            }
            if showsZoomTimeline {
                optionalTimelineLabel(
                    "缩放",
                    tint: EditorConsole.Track.zoom.stroke,
                    height: zoomTimelineHeight,
                    track: .zoom
                )
            }
            if showsScreenMotionTimeline {
                optionalTimelineLabel(
                    "3D 运镜",
                    tint: EditorConsole.Track.screenMotion.stroke,
                    height: motionTimelineHeight,
                    track: .screenMotion
                )
            }
            if showsCameraMotionTimeline {
                optionalTimelineLabel(
                    "摄像运动",
                    tint: EditorConsole.Track.cameraMotion.stroke,
                    height: motionTimelineHeight,
                    track: .cameraMotion
                )
            }
            ForEach(lowerLanes, id: \.self) { lane in postLaneLabel(lane) }
                .transaction { $0.animation = nil }
        }
        .background(Color.clear)
    }

    func timelineLabel(
        _ title: String,
        symbol: String,
        tint: Color,
        height: CGFloat,
        count: Int? = nil,
        emphasized: Bool = false) -> some View {
        EditorTimelineLaneLabel(title: title, symbol: symbol, tint: tint,
                                collapsed: timelineLabelsCollapsed, count: count,
                                emphasized: emphasized)
            .frame(height: height)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(String(format: appLocalized("%@轨道"), appLocalized(title)))
            .accessibilityAddTraits(.isHeader)
    }

    func timelineCanvas(width: CGFloat, trailingPadding: CGFloat = 0, duration: TimeInterval) -> some View {
        let cutX = snappedCutX(width: width, duration: duration)
        return ZStack(alignment: .topLeading) {
            Color.clear
                .frame(width: width, height: timelineDocumentHeight)
                .contentShape(Rectangle())
                .gesture(timelineMarqueeGesture(width: width, duration: duration))
            VStack(spacing: 0) {
                timelineRuler(width: width, duration: duration, cutX: cutX)
                    .timelineRowDivider(strong: true)
                ForEach(upperLanes, id: \.self) { lane in
                    addedLaneTimeline(lane, width: width, duration: duration)
                        .editorTimelineEdits()
                }
                .transaction { $0.animation = nil }
                mainClipTimeline(width: width, duration: duration)
                    .editorTimelineEdits()
                    .overlay(alignment: .topLeading) {
                        mainTrackDropMarker(width: width, trailingPadding: trailingPadding, duration: duration)
                    }
                    .mainTrackHairlines()
                    .zIndex(primaryVisualTransferTarget == nil ? 0 : 10)
                if showsCameraSyncTimeline {
                    cameraSyncTimeline(width: width, duration: duration)
                        .editorTimelineEdits()
                        .transition(.timelineLane)
                }
                if showsZoomTimeline {
                    zoomTimeline(width: width, duration: duration)
                        .editorTimelineEdits()
                        .transition(.timelineLane)
                }
                if showsScreenMotionTimeline {
                    motionTimeline(
                        track: .screen,
                        clips: screenMotionTimelineClips,
                        width: width,
                        duration: duration
                    )
                    .editorTimelineEdits()
                    .transition(.timelineLane)
                }
                if showsCameraMotionTimeline {
                    motionTimeline(
                        track: .camera,
                        clips: cameraMotionTimelineClips,
                        width: width,
                        duration: duration
                    )
                    .editorTimelineEdits()
                    .transition(.timelineLane)
                }
                ForEach(lowerLanes, id: \.self) { lane in
                    addedLaneTimeline(lane, width: width, duration: duration)
                        .editorTimelineEdits()
                }
                .transaction { $0.animation = nil }
            }

            timelineMarqueeOverlay().zIndex(25)
            primaryVisualTransferHint().zIndex(50)

            NativeTimelinePlayheadView(
                playbackController: playbackController,
                duration: duration,
                part: .line
            )
            .frame(width: width, height: timelineCanvasHeight)
            .allowsHitTesting(false)
            // The playhead is the authoritative current time. Keep it above
            // the passive hover guide when both occupy the same x position.
            .zIndex(20)

            // CUT-003/CUT-004: the action itself lives in the dedicated lane;
            // only its non-interactive guide enters the primary clip.
            if let cutX {
                Rectangle()
                    .fill(EditorTheme.accent)
                    .frame(width: 1, height: primaryTimelineHeight)
                    .offset(x: cutX - 0.5, y: primaryLaneTop)
                    .allowsHitTesting(false)
                    // Holding Option expresses a concrete edit target, so it
                    // outranks both the current-time and hover indicators.
                    .zIndex(30)
            }

            NativeTimelineHoverGuideView(
                location: timelineHoverLocation,
                scrollView: timelineScrollView,
                duration: duration,
                canvasHeight: timelineCanvasHeight,
                badgeY: isRestoreCutMode ? 2 : timelineRulerHeight - 22,
                isEnabled: gestureOwnership.activeIntent == nil
                    && draggedPrimarySegmentID == nil && isHoverPreviewEnabled
            )
            .frame(width: width, height: timelineDocumentHeight)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .zIndex(10)

            magneticGuide(width: width, duration: duration)

            primarySeamMergeTip(width: width, duration: duration)
                .zIndex(32)

            if trailingPadding > 1 {
                Rectangle()
                    .fill(EditorTheme.chrome(0.08))
                    .frame(width: 1, height: timelineCanvasHeight)
                    .offset(x: width)
                    .allowsHitTesting(false)

                if timelineMediaDragActive {
                    let isHoveringEnd = (mainTrackDropX ?? -1) >= width - 12
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isHoveringEnd ? EditorTheme.accent.opacity(0.12) : EditorTheme.chrome(0.035))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(
                                    isHoveringEnd ? EditorTheme.accent : EditorTheme.chrome(0.18),
                                    style: StrokeStyle(lineWidth: isHoveringEnd ? 1.5 : 1, dash: [5, 4])
                                )
                        }
                        .overlay {
                            HStack(spacing: 4) {
                                AppLineIcon(kind: .plus, size: 12)
                                Text(appLocalized("添加到末尾"))
                                    .font(.appUI(size: 11, weight: .medium))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(isHoveringEnd ? EditorTheme.accent : EditorTheme.secondaryText)
                            .padding(.horizontal, 8)
                        }
                        .frame(width: max(trailingPadding - 14, 60), height: max(primaryTimelineHeight - 10, 24))
                        .offset(x: width + 6, y: primaryLaneTop + 5)
                        .allowsHitTesting(false)
                        .zIndex(15)
                }
            }

            timelineCutToolOverlay(width: width, duration: duration)

        }
        .frame(width: width + trailingPadding, height: timelineDocumentHeight, alignment: .topLeading)
        .coordinateSpace(name: editorTimelineDocumentCoordinateSpace)
        .onDrop(of: EditorMediaDrag.types, delegate: TimelineMediaDropDelegate(
            inspect: { item in recordingDropPreview.begin(item: item,
                project: editorStore.project, durations: sourceDurations) },
            update: updateMediaDrop, exit: clearMediaDrop,
            prepare: { point, isRecording in prepareMediaDrop(at: point, width: width, duration: duration, isRecording: isRecording) },
            failed: { onError(appLocalized("无法读取拖入的素材，请重新拖入。")) }
        ))
        .onDisappear { clearMediaDrop() }
        .contentShape(Rectangle())
        .contextMenu { timelineContextMenu() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("时间线")
        .accessibilityValue(String(format: appLocalized("播放头位于 %@"), timelineTimestamp(playbackTime)))
        // All time-bound geometry (clips, waveform masks and handles) changes
        // in one display update. Do not inherit a button/delete/layout spring.
        // Explicit local ink and display-mode fades remain scoped below this.
        .transaction { $0.animation = nil }
    }

    func timelineRuler(
        width: CGFloat,
        duration: TimeInterval,
        cutX: CGFloat?
    ) -> some View {
        let visibleRange = clampedTimelineVisibleDocumentRange(width: width)
        let preparedRange = EditorTimelineWaveformPresentation.bufferedVisibleRange(
            documentWidth: width,
            visibleRange: visibleRange
        )
        let scaleLayers = EditorTimelineRulerPresentation.scaleLayers(
            duration: duration,
            width: width
        )
        let labelStep = scaleLayers.max { $0.opacity < $1.opacity }?.majorStep
        let visibleTimeRange = EditorTimelineViewportPresentation.bufferedTimeRange(
            documentWidth: width,
            duration: duration,
            visibleRange: visibleRange
        )
        return ZStack(alignment: .topLeading) {
            Color.clear
                .contentShape(Rectangle())
                .gesture(timelineRulerGesture(width: width, duration: duration))
            // The ruler is a small, viewport-bounded drawing. Rendering it in
            // the current display pass avoids the blank asynchronous frame
            // that used to appear while its size changed during zoom.
            EditorRulerTicks(
                width: width, duration: duration, preparedRange: preparedRange,
                scaleLayers: scaleLayers, labelStep: labelStep
            )
            .equatable()
            .frame(width: max(preparedRange.upperBound - preparedRange.lowerBound, 1), height: timelineRulerHeight)
            .offset(x: preparedRange.lowerBound)
            .allowsHitTesting(false)
            if primaryTrimDraft == nil && primaryReorderDraft == nil && isRestoreCutMode {
                let junctions = primarySegmentJunctions
                let visibleJunctionIndices = EditorTimelineViewportPresentation
                    .visiblePointIndices(
                        in: junctions,
                        timeRange: visibleTimeRange,
                        time: \.outputTime
                    )
                ForEach(visibleJunctionIndices, id: \.self) { index in
                    let junction = junctions[index]
                    let junctionX = CGFloat(
                        junction.outputTime / max(duration, 0.001)
                    ) * width
                    segmentJunctionAction(junction)
                        .offset(
                            x: min(max(junctionX - 11, 0), max(width - 22, 0)),
                            y: timelineRulerHeight - 22
                        )
                }
                if let leadingGap = primaryLeadingGap {
                    leadingGapAction(leadingGap)
                        .offset(x: 0, y: timelineRulerHeight - 22)
                }
                if let trailingGap = primaryTrailingGap {
                    trailingGapAction(trailingGap)
                        .offset(x: max(width - 22, 0), y: timelineRulerHeight - 22)
                }
            }
            if let cutX {
                AppLineIcon(kind: .scissors, size: 16)
                    .font(.appUI(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(EditorTheme.accent))
                    .offset(x: cutX - 9, y: timelineRulerHeight - 20)
                    .allowsHitTesting(false)
                    .zIndex(31)
            }
        }
        .frame(width: width, height: timelineRulerHeight)
        .overlay(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                recordingMarkerRuler(width: width, duration: duration, visibleRange: visibleTimeRange)
            }
            .frame(width: width, height: timelineRulerHeight, alignment: .topLeading)
        }
    }

    func clampedTimelineVisibleDocumentRange(width: CGFloat) -> ClosedRange<CGFloat> {
        EditorTimelineViewportPresentation.visibleDocumentRange(
            documentWidth: width,
            nativeVisibleRect: timelineScrollView?.documentVisibleRect,
            fallback: timelineVisibleDocumentRange
        )
    }

    func installTimelineBoundsObservation(on scrollView: NSScrollView?) {
        removeTimelineBoundsObservation()
        guard let scrollView else {
            timelineVisibleDocumentRange = 0...max(timelineContentWidth, 1)
            return
        }
        let clipView = scrollView.contentView
        clipView.postsBoundsChangedNotifications = true
        updateTimelineVisibleDocumentRange(from: scrollView)
        timelineBoundsObservation = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak scrollView] _ in
            guard let scrollView else { return }
            MainActor.assumeIsolated {
                timelineViewportUpdate.submit { [weak scrollView] in
                    guard let scrollView else { return }
                    updateTimelineVisibleDocumentRange(from: scrollView)
                }
            }
        }
    }

    func updateTimelineVisibleDocumentRange(from scrollView: NSScrollView) {
        let visible = scrollView.documentVisibleRect
        let width = max(timelineContentWidth, 1)
        let lower = min(max(visible.minX, 0), width)
        let upper = min(max(visible.maxX, lower), width)
        let next = lower...upper
        let currentBucket = EditorTimelineWaveformPresentation.bufferedVisibleRange(
            documentWidth: width,
            visibleRange: timelineVisibleDocumentRange
        )
        let nextBucket = EditorTimelineWaveformPresentation.bufferedVisibleRange(
            documentWidth: width,
            visibleRange: next
        )
        // Native scrolling moves already-rendered document layers smoothly.
        // The buffered viewport already owns enough labels, clips and waveform
        // on both sides. Publishing SwiftUI state every 40 points only creates
        // a periodic hitch during play/pause searching, so advance presentation
        // state solely when that prepared viewport bucket changes.
        if currentBucket != nextBucket {
            timelineVisibleDocumentRange = next
        }
    }

    func removeTimelineBoundsObservation() {
        timelineViewportUpdate.cancel()
        if let timelineBoundsObservation {
            NotificationCenter.default.removeObserver(timelineBoundsObservation)
            self.timelineBoundsObservation = nil
        }
    }

    func timelineRulerGesture(width: CGFloat, duration: TimeInterval) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(editorTimelineDocumentCoordinateSpace))
            .onChanged { value in
                if rulerPress == nil {
                    let progress = min(max(playbackController.outputTime / max(duration, 0.001), 0), 1)
                    // Use the live scroll bounds for pointer input. The drawing
                    // range can still be on its initial bucket during attachment.
                    let visibleRange = timelineScrollView.flatMap { scroll -> ClosedRange<CGFloat>? in
                        let bounds = scroll.contentView.bounds
                        return bounds.width > 1 ? bounds.minX...bounds.maxX : nil
                    } ?? (0...width)
                    rulerPress = EditorTimelineRulerPress(
                        start: value.startLocation,
                        playheadX: CGFloat(progress) * width,
                        visibleRange: visibleRange
                    )
                }
                if case let .playhead(offset) = rulerPress {
                    guard gestureOwnership.activeIntent == .scrub || Self.isTimelinePointerDrag(value.translation),
                          beginTimelineGesture(.scrub) else { return }
                    // Playhead scrubbing only updates native CALayer geometry and
                    // coalesces AVFoundation seeks internally via EditorScrubSeekCoalescer;
                    // bypassing the display-link coalescer keeps the playhead locked 1:1 to the pointer.
                    playbackController.updateScrubbing(to: rulerTime(atX: value.location.x + offset,
                                                                   width: width, duration: duration))
                } else {
                    updateTimelineMarquee(value, width: width, duration: duration)
                }
            }
            .onEnded { value in
                guard let press = rulerPress else { return }
                defer { rulerPress = nil }
                switch press {
                case let .playhead(offset):
                    EditorDragFrameCoalescer.shared.flush()
                    guard gestureOwnership.activeIntent == .scrub else { return }
                    playbackController.updateScrubbing(to: rulerTime(atX: value.location.x + offset,
                                                                   width: width, duration: duration))
                    playbackController.endScrubbing()
                    endTimelineGesture(.scrub)
                case .background:
                    finishTimelineBackgroundPress(value, width: width, duration: duration) { point in
                        guard beginTimelineGesture(.scrub) else { return }
                        playbackController.seek(to: rulerTime(atX: point.x, width: width, duration: duration), pausing: true)
                        endTimelineGesture(.scrub)
                    }
                }
            }
    }

    private func rulerTime(atX x: CGFloat, width: CGFloat, duration: TimeInterval) -> TimeInterval {
        let time = EditorTimelineMath.clampedTime(atX: Double(x), width: Double(width), duration: duration)
        return magneticTime(snappedTimelineTime(time), width: width, duration: duration)
    }
}
