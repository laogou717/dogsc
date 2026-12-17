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

/// A lane owns its observation scope. Avoid evaluating the whole document
/// in the native scroll view when one lane needs a new selection highlight.
struct EditorTimelineLaneContent<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}

extension EditorTimelineView {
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
        isOn ? EditorTheme.focus : EditorTheme.secondaryText
    }

    private var controlDivider: some View {
        Rectangle().fill(EditorTheme.chrome(0.10)).frame(width: 1, height: 15)
            .padding(.horizontal, layout.compactTimelineControls ? 2 : 7)
    }

    private var timelineAddMenu: some View {
        EditorActionMenu(title: "添加到时间线", items: [
            .action("在播放头添加字幕", systemImage: "captions.bubble") { editorStore.addSubtitleAtPlayhead() },
            .action("在播放头插入黑场", systemImage: "rectangle.fill", isEnabled: !sourceDurations.isEmpty) {
                insertBlackAtPlayhead()
            },
            .action("在播放头位置添加定格画面", systemImage: "pause.rectangle", isEnabled: canFreezeAtPlayhead) {
                freezeAtPlayhead()
            }
        ]) {
            HStack(spacing: 5) {
                TimelineGlyph(kind: .plus)
                if !layout.iconOnlyTimelineControls { Text(appLocalized("添加")).lineLimit(1).fixedSize() }
                TimelineGlyph(kind: .down, size: 12)
            }
            .font(.appUI(size: 12.5, weight: .medium))
            .foregroundStyle(EditorTheme.secondaryText)
            .padding(.horizontal, 6)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .disabled(timelineDuration <= 0)
        .accessibilityIdentifier("editor.timeline.add")
    }

    private var timelineEditButtons: some View {
        timelineCapsule {
            Button {
                editorStore.prepareForUserUndoOrRedo()
                undoManager?.undo()
            } label: {
                TimelineGlyph(kind: .undo, size: 16).frame(width: 28, height: 28)
            }
            .disabled(!canUndo)
            .help(appLocalized("撤销（⌘Z）"))
            .accessibilityLabel(appLocalized("撤销"))
            .accessibilityIdentifier("editor.timeline.undo")

            Button {
                editorStore.prepareForUserUndoOrRedo()
                undoManager?.redo()
            } label: {
                TimelineGlyph(kind: .redo, size: 16).frame(width: 28, height: 28)
            }
            .disabled(!canRedo)
            .help(appLocalized("重做（⇧⌘Z）"))
            .accessibilityLabel(appLocalized("重做"))
            .accessibilityIdentifier("editor.timeline.redo")

            EditorTimelineLaneContent {
                // Read the resting clock in this small scope, never the playback clock
                // in the track tree. Recheck at dispatch in case playback has moved.
                let _ = restingClock.time
                Button {
                    if canSplitCurrentTimelineSelectionAtPlayhead { splitCurrentTimelineSelectionAtPlayhead() }
                } label: {
                    TimelineGlyph(kind: .split, size: 16).frame(width: 28, height: 28)
                }
                .disabled(!canSplitCurrentTimelineSelectionAtPlayhead)
                .help(appLocalized(currentTimelineSplitHelp))
                .accessibilityLabel(appLocalized(currentTimelineSplitAccessibilityLabel))
                .accessibilityIdentifier("editor.timeline.split")
            }

            EditorTimelineLaneContent {
                Button {
                    _ = removeCurrentTimelineSelection()
                } label: {
                    TimelineGlyph(kind: .trash, size: 16).frame(width: 28, height: 28)
                }
                .disabled(!canRemoveCurrentTimelineSelection)
                .help(currentTimelineDeleteHelp)
                .accessibilityLabel(appLocalized(currentTimelineDeleteAccessibilityLabel))
                .accessibilityIdentifier("editor.timeline.primary.delete")
            }
        }
        .buttonStyle(EditorTimelineControlButtonStyle())
        .foregroundStyle(EditorTheme.secondaryText)
    }

    private func zoomControls() -> some View {
        let maximumTimelineZoom = EditorTimelineZoomPolicy.maximum
        let zoomSliderPosition = Binding<Double>(
            get: {
                zoomControl.slider.fraction
            },
            set: { position in
                let clampedPosition = min(max(position, 0), 1)
                // EditorSlider already coalesces drags and flushes on release.
                // A second display link adds a refresh of latency to each step.
                zoomTimeline(to: pow(maximumTimelineZoom, clampedPosition), pointerViewportX: nil)
            }
        )

        return HStack(spacing: 4) {
            timelineBarButton("适应", icon: .fit, isOn: false) {
                timelineZoomInputCoalescer.cancel()
                zoomTimeline(to: 1, pointerViewportX: nil)
            }
            .disabled(settledZoom <= 1.01)
            .help(appLocalized("显示完整时间线（F）"))
            .accessibilityLabel("显示完整时间线")
            .accessibilityIdentifier("editor.timeline.zoom-to-fit")

            timelineCapsule {
                Button { enqueueTimelineZoom(scaleBy: 1 / 1.5) } label: {
                    TimelineGlyph(kind: .minus, size: 14).frame(width: 28, height: 28)
                }
                .buttonStyle(EditorTimelineControlButtonStyle())
                .foregroundStyle(EditorTheme.secondaryText)
                .disabled(settledZoom <= EditorTimelineZoomPolicy.minimum)
                .help(settledZoom <= EditorTimelineZoomPolicy.minimum
                    ? appLocalized("已显示完整时间线")
                    : appLocalized("缩小时间线，显示更多内容"))
                .accessibilityLabel("缩小时间线")
                EditorSlider(value: zoomSliderPosition, range: 0...1, showsFloatingValue: false, livePosition: zoomControl.slider, onEditingChanged: { editing in
                    if editing { timelineZoomInputCoalescer.cancel() }
                })
                    .frame(width: layout.compactTimelineControls ? 64 : 96)
                    .help("向左显示更多内容，向右放大查看细节")
                    .accessibilityLabel("时间线缩放")
                    .accessibilityValue("\(Int((settledZoom * 100).rounded()))%")
                Button { enqueueTimelineZoom(scaleBy: 1.5) } label: {
                    TimelineGlyph(kind: .plus, size: 14).frame(width: 28, height: 28)
                }
                .buttonStyle(EditorTimelineControlButtonStyle())
                .foregroundStyle(EditorTheme.secondaryText)
                .disabled(settledZoom >= maximumTimelineZoom)
                .help(settledZoom >= maximumTimelineZoom
                    ? appLocalized("已达到最大缩放")
                    : appLocalized("放大时间线，精确查看片段"))
                .accessibilityLabel("放大时间线")
            }
        }
    }

    func timelineControls() -> some View {
        return HStack(spacing: 4) {
            timelineToolPicker
            controlDivider
            timelineEditButtons
                .firstUseTourTarget("editor.cuts", in: .editor, highlight: .rounded(7))
            controlDivider
            timelineAddMenu
            recordingMarkerMenu
            if !layout.compactTimelineControls { controlDivider }
            Button { EditorMenuBridge.shared.quickPromptRequest.send() } label: {
                HStack(spacing: 6) {
                    AppLineIcon(kind: .sparkle, size: 17).foregroundStyle(EditorTheme.focus)
                    if !layout.iconOnlyTimelineControls {
                        Text(appLocalized("AI 剪辑"))
                            .font(.appUI(size: 12.5, weight: .semibold)).lineLimit(1)
                            .foregroundStyle(EditorTheme.primaryText)
                    }
                }
                .padding(.horizontal, 6).frame(height: 28).contentShape(Rectangle())
            }
            .buttonStyle(EditorTimelineControlButtonStyle())
            .help(appLocalized("告诉助手你想怎么剪辑"))
            .accessibilityLabel(appLocalized("AI 剪辑"))
            .accessibilityIdentifier("editor.timeline.assistant")
            Spacer(minLength: 8)

            HStack(spacing: 4) {
                timelineDisplayModePicker

                timelineBarButton("吸附", icon: .magnet, isOn: isSnappingEnabled) {
                    isSnappingEnabled.toggle()
                }
                .help(appLocalized(isSnappingEnabled
                    ? "吸附播放头、相邻片段边缘和字幕起止；按住 ⌘ 拖动临时关闭"
                    : "吸附已关闭，点击开启") + "  N")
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
                    ? "扫视已开启。指针只预览画面，S、Q、W 在播放头处剪辑"
                    : "扫视：开启后指针扫过时间线即在画布显示该帧"))
                .accessibilityLabel("时间线悬浮预览")
                .accessibilityValue(appLocalized(isHoverPreviewEnabled ? "开关状态 · 开启" : "开关状态 · 关闭"))
                .accessibilityIdentifier("editor.timeline.hover-preview-toggle")

                controlDivider
                EditorTimelineLaneContent { zoomControls() }
                Button { EditorMenuBridge.shared.shortcutCheatsheetRequest.send() } label: {
                    AppLineIcon(kind: .keyboard, size: 17)
                        .frame(width: 28, height: 28).contentShape(Rectangle())
                        .foregroundStyle(EditorTheme.bodyText)
                }
                .buttonStyle(EditorTimelineControlButtonStyle())
                .help(appLocalized("键盘快捷键"))
                .accessibilityLabel(appLocalized("键盘快捷键"))
                .accessibilityIdentifier("editor.timeline.keyboard")
            }
        }
        .padding(.horizontal, layout.compactTimelineControls ? 10 : 18)
        .frame(height: timelineControlsHeight)
        .background { Color.clear.contentShape(Rectangle()).onTapGesture { clearTimelineSelection() } }
    }




    /// Mockup `.tb`: a flat 28pt key, 12.5pt label beside a 16pt glyph. An
    /// engaged toggle is told by its accent ink alone.
    private func timelineBarButton(
        _ title: String,
        icon: TimelineGlyph.Kind,
        isOn: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                TimelineGlyph(kind: icon, size: 16)
                if !layout.iconOnlyTimelineControls {
                    Text(appLocalized(title)).lineLimit(1).fixedSize()
                }
            }
            .font(.appUI(size: 12.5, weight: .medium))
            .foregroundStyle(timelineToggleInk(isOn))
            .padding(.horizontal, layout.iconOnlyTimelineControls ? 6 : 9)
            .frame(minWidth: 28)
            .frame(height: 28)
            .background(EditorTheme.focus.opacity(isOn ? 0.085 : 0),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .animation(SpringMotion.micro, value: isOn)
            .contentShape(Rectangle())
        }
        .buttonStyle(EditorTimelineControlButtonStyle())
    }

    /// Mockup `.seg`: a 2pt well (fill) with a raised thumb for the choice.
    private func timelineSegment<Option: Equatable>(
        _ options: [(title: String, icon: TimelineGlyph.Kind, value: Option, help: String, id: String)],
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
                        TimelineGlyph(kind: option.icon, size: 16)
                        if !layout.iconOnlyTimelineControls {
                            Text(appLocalized(option.title)).lineLimit(1).fixedSize()
                        }
                    }
                    .font(.appUI(size: 12.5, weight: .medium))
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

    /// 选择 (A) / 切割 (B) / 平移 (H). Cut splits the clip under the click, then the
    /// tool stays until A or Esc.
    private var timelineToolPicker: some View {
        timelineSegment(
            [
                (title: "选择", icon: .pointer, value: EditorTimelineTool.select,
                 help: "选择（A）：点选、拖动移动、拖两端修剪", id: "editor.timeline.tool.select"),
                (title: "切割", icon: .cut, value: EditorTimelineTool.cut,
                 help: "切割（B）：点哪切哪，可以连续切；按 A 或 Esc 回到选择", id: "editor.timeline.tool.cut"),
                (title: "平移", icon: .hand, value: EditorTimelineTool.hand,
                 help: "平移（H） · 拖动查看其他位置，按 A 或 Esc 回到选择", id: "editor.timeline.tool.hand"),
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
                (title: "画面", icon: .picture, value: false,
                 help: "片段显示画面缩略图与波形", id: "editor.timeline.display.film"),
                (title: "波形", icon: .wave, value: true,
                 help: "片段显示放大的音频波形", id: "editor.timeline.display.waveform"),
            ],
            selection: usesWaveformClips,
            namespaceID: "display-mode"
        ) { waveform in
            if gestureOwnership.activeIntent != nil || editorStore.interaction != nil {
                cancelActiveTimelineGesture()
            }
            withAnimation(SpringMotion.snappy) { usesWaveformClips = waveform }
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
                timelineLabel("主轨道", symbol: .video, tint: EditorTimelineHue.primary.solid,
                    height: primaryTimelineHeight, count: primaryDisplaySegments.count, emphasized: true)
            }
            .mainTrackHairlines()
            if showsCameraSyncTimeline {
                timelineLabel(
                    "摄像同步",
                    symbol: .wave,
                    tint: EditorTheme.focus,
                    height: cameraSyncTimelineHeight)
                .transition(.timelineLane)
            }
            if motionGroupFolded {
                foldedMotionLabel
            }
            if showsZoomTimeline {
                optionalTimelineLabel(
                    "缩放",
                    tint: EditorTimelineHue.zoom.solid,
                    height: zoomTimelineHeight,
                    track: .zoom
                )
            }
            if showsScreenMotionTimeline {
                optionalTimelineLabel(
                    "3D 运镜",
                    tint: EditorTimelineHue.motion3D.solid,
                    height: motionTimelineHeight,
                    track: .screenMotion
                )
            }
            if showsCameraMotionTimeline {
                optionalTimelineLabel(
                    "摄像运动",
                    tint: EditorTimelineHue.cameraMotion.solid,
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
        symbol: TimelineGlyph.Kind,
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

    func timelineCanvas(width: CGFloat, duration: TimeInterval) -> some View {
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
                TimelineInsertionStrip(preview: recordingDropPreview, width: width, height: primaryTimelineHeight,
                                       viewport: clampedTimelineVisibleDocumentRange(width: width),
                                       overlayMarker: mainTrackDropX) {
                    EditorTimelineLaneContent { mainClipTimeline(width: width, duration: duration) }
                        .editorTimelineEdits()
                }
                    .mainTrackHairlines()
                    .zIndex(primaryVisualTransferTarget == nil ? 0 : 10)
                if showsCameraSyncTimeline {
                    EditorTimelineLaneContent { cameraSyncTimeline(width: width, duration: duration) }
                        .editorTimelineEdits()
                        .transition(.timelineLane)
                }
                if motionGroupFolded {
                    foldedMotionTimeline(width: width, duration: duration)
                        .transition(.timelineLane)
                }
                if showsZoomTimeline {
                    EditorTimelineLaneContent { zoomTimeline(width: width, duration: duration) }
                        .editorTimelineEdits()
                        .transition(.timelineLane)
                }
                if showsScreenMotionTimeline {
                    EditorTimelineLaneContent {
                        motionTimeline(
                            track: .screen,
                            clips: screenMotionTimelineClips,
                            width: width,
                            duration: duration
                        )
                    }
                    .editorTimelineEdits()
                    .transition(.timelineLane)
                }
                if showsCameraMotionTimeline {
                    EditorTimelineLaneContent {
                        motionTimeline(
                            track: .camera,
                            clips: cameraMotionTimelineClips,
                            width: width,
                            duration: duration
                        )
                    }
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

            // CUT-003/CUT-004: the action itself lives in the dedicated lane;
            // only its non-interactive guide enters the primary clip.
            if let cutX {
                Rectangle()
                    .fill(EditorTheme.accent)
                    .frame(width: 1, height: primaryTimelineHeight)
                    .offset(x: cutX - 0.5, y: primaryLaneTop)
                    .allowsHitTesting(false)
                    // Keep the edit target above the passive hover guide.
                    .zIndex(30)
            }

            EditorTimelineLaneContent {
                NativeTimelineHoverGuideView(
                    location: timelineHoverLocation,
                    scrollView: timelineScrollView,
                    duration: duration,
                    canvasHeight: timelineCanvasHeight,
                    badgeY: isRestoreCutMode ? 2 : timelineRulerHeight - 22,
                    isEnabled: gestureOwnership.activeIntent == nil
                        && draggedPrimarySegmentID == nil && isHoverPreviewEnabled
                )
            }
            .frame(width: width, height: timelineDocumentHeight)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .zIndex(10)

            EditorTimelineLaneContent { magneticGuide(width: width, duration: duration) }

            primarySeamMergeTip(width: width, duration: duration)
                .zIndex(32)

            timelineToolOverlay(width: width, duration: duration)

        }
        .frame(width: width, height: timelineDocumentHeight, alignment: .topLeading)
        .coordinateSpace(name: editorTimelineDocumentCoordinateSpace)
        .padding(.horizontal, TimelineAxis.inset)
        .onDrop(of: EditorMediaDrag.types, delegate: TimelineMediaDropDelegate(
            inspect: { item in recordingDropPreview.begin(item: item,
                project: editorStore.project, durations: sourceDurations) },
            update: { point, isRecording in
                updateMediaDrop(at: TimelineAxis.mediaPoint(point), isRecording: isRecording, width: width, duration: duration)
            }, exit: clearMediaDrop,
            prepare: { point, isRecording in prepareMediaDrop(at: TimelineAxis.mediaPoint(point), width: width, duration: duration, isRecording: isRecording) },
            failed: { onError(appLocalized("无法读取拖入的素材，请重新拖入。")) }
        ))
        .onDisappear { clearMediaDrop() }
        .contentShape(Rectangle())
        .contextMenu { EditorDeferredMenuContent { timelineContextMenu() } }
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
            NativeTimelineRulerInput(doubleClick: { point in
                let time = rulerTime(atX: TimelineAxis.mediaPoint(point).x, width: width, duration: duration)
                toggleRecordingMarker(at: time)
            }) { phase, point in
                handleRulerPointer(phase, at: TimelineAxis.mediaPoint(point), width: width, duration: duration)
            }
            .frame(width: TimelineAxis.documentWidth(width), height: timelineRulerHeight)
            .frame(width: width)
            .accessibilityHidden(true)
            EditorTimelineLaneContent {
                TimelineRulerSelection(bands: rulerSelection(), viewport: preparedRange,
                                       pointsPerSecond: width / max(duration, 0.001))
                    .frame(height: timelineRulerHeight)
            }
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
            if isRestoreCutMode && gestureOwnership.primaryEdgeID == nil && primaryReorderDraft == nil {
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
                TimelineGlyph(kind: .cut, size: 16)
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
            nativeVisibleRect: timelineScrollView?.timelineVisibleMediaRect,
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
        if let document = scrollView.documentView as? NativeTimelineDocument, document.isProjecting {
            document.presentProjection()
            return
        }
        let visible = scrollView.timelineVisibleMediaRect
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

    private func handleRulerPointer(
        _ phase: NSEvent.EventType, at point: CGPoint, width: CGFloat, duration: TimeInterval
    ) {
        if phase == .leftMouseDown {
            let progress = min(max(playbackController.outputTime / max(duration, 0.001), 0), 1)
            // The drawing range can still be on its initial bucket during attachment.
            let visibleRange = timelineScrollView.flatMap { scroll -> ClosedRange<CGFloat>? in
                let bounds = scroll.timelineVisibleMediaRect
                return bounds.width > 1 ? bounds.minX...bounds.maxX : nil
            } ?? (0...width)
            rulerPress = EditorTimelineRulerPress(start: point, playheadX: CGFloat(progress) * width,
                                                visibleRange: visibleRange)
            return
        }

        // A structural edit, Escape or deactivation can retire this press.
        guard let press = rulerPress else { return }
        let ended = phase == .leftMouseUp
        defer { if ended { rulerPress = nil } }
        if let offset = press.playheadOffset {
            guard gestureOwnership.activeIntent == .scrub || Self.isTimelinePointerDrag(from: press.start, to: point),
                  beginTimelineGesture(.scrub) else { return }
            // The native playhead follows every movement. The transport coalesces the seeks.
            playbackController.updateScrubbing(to: rulerTime(atX: point.x + offset, width: width, duration: duration))
            if ended {
                playbackController.endScrubbing()
                endTimelineGesture(.scrub)
            }
        } else if ended {
            finishTimelineBackgroundPress(from: press.start, to: point, width: width, duration: duration) { location in
                guard beginTimelineGesture(.scrub) else { return }
                if NSEvent.modifierFlags.intersection([.shift, .command]).isEmpty {
                    clearTimelineSelection()
                }
                playbackController.seek(to: rulerTime(atX: location.x, width: width, duration: duration), pausing: true)
                endTimelineGesture(.scrub)
            }
        } else {
            updateTimelineMarquee(from: press.start, to: point, width: width, duration: duration)
        }
    }

    private func rulerTime(atX x: CGFloat, width: CGFloat, duration: TimeInterval) -> TimeInterval {
        let time = EditorTimelineMath.clampedTime(atX: Double(x), width: Double(width), duration: duration)
        return magneticTime(snappedTimelineTime(time), width: width, duration: duration)
    }
}
