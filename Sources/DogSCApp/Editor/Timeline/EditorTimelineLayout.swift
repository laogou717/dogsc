import AVFoundation
import AppKit
import RecorderCore
import SwiftUI
import Combine

struct EditorTimelineControlButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> Body {
        Body(configuration: configuration)
    }

    struct Body: View {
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

/// Keep canvas-element observation local to the two selection commands.
private struct TimelineSelectionCommands<Content: View>: View {
    @ObservedObject private var elements = MotionElementEditor.shared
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
            }
        ]) {
            TimelineGlyph(kind: .plus, size: 16)
                .foregroundStyle(EditorTheme.primaryText)
                .frame(width: 29, height: 29)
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
            .disabled(!history.canUndo)
            .help(appLocalized("撤销（⌘Z）"))
            .accessibilityLabel(appLocalized("撤销"))
            .accessibilityIdentifier("editor.timeline.undo")

            Button {
                editorStore.prepareForUserUndoOrRedo()
                undoManager?.redo()
            } label: {
                TimelineGlyph(kind: .redo, size: 16).frame(width: 28, height: 28)
            }
            .disabled(!history.canRedo)
            .help(appLocalized("重做（⇧⌘Z）"))
            .accessibilityLabel(appLocalized("重做"))
            .accessibilityIdentifier("editor.timeline.redo")

            controlDivider

            EditorViewScope {
                // Read the resting clock in this small scope, never the playback clock
                // in the track tree. Recheck at dispatch in case playback has moved.
                let _ = restingClock.time
                Button {
                    if canSplitCurrentTimelineSelectionAtPlayhead { splitCurrentTimelineSelectionAtPlayhead() }
                } label: {
                    TimelineGlyph(kind: .split, size: 16).frame(width: 28, height: 28)
                }
                .disabled(!canSplitCurrentTimelineSelectionAtPlayhead)
                .help(String(format: appLocalized(currentTimelineSplitHelp), editorStore.shortcuts[.split].label))
                .accessibilityLabel(appLocalized(currentTimelineSplitAccessibilityLabel))
                .accessibilityIdentifier("editor.timeline.split")
            }

            EditorViewScope {
                Button { freezeAtPlayhead() } label: {
                    TimelineGlyph(kind: .freezeFrame, size: 16).frame(width: 28, height: 28)
                }
                .disabled(timelineDuration <= 0 || !canFreezeAtPlayhead)
                .help(appLocalized("在播放头定格"))
                .accessibilityLabel(appLocalized("定格"))
                .accessibilityIdentifier("editor.timeline.freeze")
            }

            TimelineSelectionCommands {
                Button { duplicateTimelineClips() } label: {
                    TimelineGlyph(kind: .duplicate, size: 16).frame(width: 29, height: 29)
                }
                .disabled(!canDuplicateTimelineClips)
                .help(String(format: appLocalized("在所选片段后制作副本（%@）"), editorStore.shortcuts[.duplicate].label))
                .accessibilityLabel(appLocalized("制作副本"))
                .accessibilityIdentifier("editor.timeline.duplicate")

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
            .help(String(format: appLocalized("显示完整时间线（%@）"), editorStore.shortcuts[.fit].label))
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
                EditorSlider(value: zoomSliderPosition, range: 0...1, resetValue: 0, showsFloatingValue: false, livePosition: zoomControl.slider, onEditingChanged: { editing in
                    if editing { timelineZoomInputCoalescer.cancel() }
                    (timelineScrollView?.documentView as? NativeTimelineDocument)?.setSliderEditing(editing)
                })
                    .frame(width: layout.compactTimelineControls ? 64 : 96)
                    .help(appLocalized("向左显示更多内容，向右放大查看细节") + " · " + appLocalized("双击显示完整时间线"))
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
        Group {
            if playbackController.voiceover.isActive {
                EditorVoiceoverStatus(session: playbackController.voiceover)
            } else {
                standardTimelineControls()
            }
        }
        .frame(height: timelineControlsHeight)
        .task(id: attributeNotice?.id) {
            guard let notice = attributeNotice else { return }
            try? await Task.sleep(for: .seconds(2.4))
            if !Task.isCancelled, attributeNotice?.id == notice.id { attributeNotice = nil }
        }
    }

    private func standardTimelineControls() -> some View {
        HStack(spacing: 4) {
            timelineToolPicker.padding(.trailing, 6)
            timelineEditButtons
                .firstUseTourTarget("editor.cuts", in: .editor, highlight: .rounded(7))
            recordingMarkerMenu
            timelineAddMenu
            EditorVoiceoverButton(player: playbackController, store: editorStore, clock: restingClock, onError: onError) {
                if isPostLaneHidden(.audio) { setPostLane(.audio, visible: true) }
                if isLaneGroupCollapsed(.audio) { toggleLaneGroup(.audio) }
            }
            .disabled(isCameraSyncEditing || editorStore.selection == .crop)
            if !layout.compactTimelineControls { controlDivider }
            TimelineAssistantButton(compact: layout.iconOnlyTimelineControls)
            Spacer(minLength: 8)
                .overlay {
                    // Let the controls determine available width. Feedback
                    // never displaces a button or covers the ruler below.
                    if let notice = attributeNotice {
                        ViewThatFits(in: .horizontal) {
                            Text(notice.text).fixedSize()
                            Text(notice.compact).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        }
                        .font(EditorTypography.caption)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(EditorTheme.primaryText)
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(.regularMaterial, in: Capsule())
                        .accessibilityLabel(notice.text)
                        .allowsHitTesting(false)
                    }
                }

            HStack(spacing: 4) {
                timelineDisplayModePicker

                timelineBarButton("吸附", icon: .magnet, isOn: isSnappingEnabled) {
                    isSnappingEnabled.toggle()
                }
                .help(appLocalized(isSnappingEnabled
                    ? "吸附到播放头、片段边缘和字幕起止。拖动中按住 ⌥ 或 ⌘ 可临时关闭。"
                    : "吸附已关闭，点击开启") + "  " + editorStore.shortcuts[.snap].label)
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
                .help(isHoverPreviewEnabled ? editorStore.shortcuts.skimmingHelp
                      : appLocalized("扫视：开启后指针扫过时间线即在画布显示该帧"))
                .accessibilityLabel("时间线悬浮预览")
                .accessibilityValue(appLocalized(isHoverPreviewEnabled ? "开关状态 · 开启" : "开关状态 · 关闭"))
                .accessibilityIdentifier("editor.timeline.hover-preview-toggle")

                controlDivider
                EditorViewScope { zoomControls() }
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
        .padding(.horizontal, 10)
        .frame(height: timelineControlsHeight)
        .background { Color.clear.contentShape(Rectangle()).onTapGesture { clearTimelineSelection() } }
    }

    private func timelineBarButton(
        _ title: String,
        icon: TimelineGlyph.Kind,
        isOn: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            TimelineGlyph(kind: icon, size: 16)
                .foregroundStyle(timelineToggleInk(isOn))
                .frame(width: 29, height: 29)
                .background(EditorTheme.focus.opacity(isOn ? 0.085 : 0),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .animation(SpringMotion.micro, value: isOn)
                .contentShape(Rectangle())
        }
        .buttonStyle(EditorTimelineControlButtonStyle())
        .accessibilityLabel(appLocalized(title))
    }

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
                    TimelineGlyph(kind: option.icon, size: 16)
                        .foregroundStyle(selected ? EditorTheme.primaryText : EditorTheme.secondaryText)
                        .frame(width: layout.compactTimelineControls ? 29 : 35, height: 27)
                        .contentShape(Rectangle())
                        .background {
                            if selected {
                                EditorRaisedThumb(shape: RoundedRectangle(cornerRadius: 7, style: .continuous))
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
        .background(EditorTheme.inset, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    /// 选择 (A) / 切割 (B) / 平移 (H). Cut splits the clip under the click, then the
    /// tool stays until A or Esc.
    private var timelineToolPicker: some View {
        timelineSegment(
            [
                (title: "选择", icon: .pointer, value: EditorTimelineTool.select,
                 help: String(format: appLocalized("选择（%@）：点选、拖动移动、拖两端修剪"), editorStore.shortcuts[.select].label), id: "editor.timeline.tool.select"),
                (title: "切割", icon: .cut, value: EditorTimelineTool.cut,
                 help: String(format: appLocalized("切割（%@）：点哪切哪，可以连续切，按 %@ 或 Esc 回到选择"), editorStore.shortcuts[.blade].label, editorStore.shortcuts[.select].label), id: "editor.timeline.tool.cut"),
                (title: "平移", icon: .hand, value: EditorTimelineTool.hand,
                 help: String(format: appLocalized("平移（%@） · 拖动查看其他位置，按 %@ 或 Esc 回到选择"), editorStore.shortcuts[.hand].label, editorStore.shortcuts[.select].label), id: "editor.timeline.tool.hand"),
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
        ) { setWaveformDisplay($0) }
        .accessibilityLabel("片段显示方式")
    }

    private func setWaveformDisplay(_ waveform: Bool) {
        if gestureOwnership.activeIntent != nil || editorStore.interaction != nil {
            cancelActiveTimelineGesture()
        }
        withAnimation(SpringMotion.snappy) { usesWaveformClips = waveform }
    }

    var timelineLabels: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: timelineMarkerHeight).accessibilityHidden(true)
            timelineTrackManager
                .frame(height: timelineScaleHeight - timelineMarkerHeight)
                .timelineRowDivider(strong: true)
            if showsKeyboardRow {
                EditorTimelineLaneLabel(title: "按键", symbol: .keyboard,
                    onHide: { editorStore.showsKeyboardTrack = false }, collapsed: timelineLabelsCollapsed)
                    .frame(height: keyboardRowHeight)
                    .timelineRowDivider(strong: false)
            }
            ForEach(upperLanes, id: \.self) { lane in postLaneLabel(lane) }
                .transaction { $0.animation = nil }
            timelineLabel("画面", symbol: .pictureTrack, tint: EditorTimelineHue.primary.solid,
                          height: primaryTimelineHeight, emphasized: true)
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
                    "运镜",
                    tint: EditorTimelineHue.zoom.solid,
                    height: zoomTimelineHeight,
                    track: .zoom
                )
            }
            if showsScreenMotionTimeline {
                optionalTimelineLabel(
                    "3D",
                    tint: EditorTimelineHue.motion3D.solid,
                    height: motionTimelineHeight,
                    track: .screenMotion
                )
            }
            if showsCameraMotionTimeline {
                optionalTimelineLabel(
                    "镜头",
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
        emphasized: Bool = false) -> some View {
        EditorTimelineLaneLabel(title: title, symbol: symbol, tint: tint,
                                onHide: emphasized ? { setWaveformDisplay(!usesWaveformClips) } : nil,
                                collapsed: timelineLabelsCollapsed, emphasized: emphasized,
                                lock: emphasized ? lockBinding(for: .primary) : nil,
                                showsFilm: emphasized ? !usesWaveformClips : nil)
            .frame(height: height)
            .accessibilityElement(children: .contain)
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
                EditorViewScope { timelineRuler(width: width, duration: duration, cutX: cutX) }
                    .timelineRowDivider(strong: true)
                if showsKeyboardRow {
                    EditorViewScope { keyboardTimeline(width: width, duration: duration) }
                        .frame(width: width, height: keyboardRowHeight)
                        .timelineRowDivider(strong: false)
                }
                ForEach(upperLanes, id: \.self) { lane in
                    EditorViewScope { addedLaneTimeline(lane, width: width, duration: duration) }
                        .editorTimelineEdits()
                }
                .transaction { $0.animation = nil }
                TimelineInsertionStrip(preview: recordingDropPreview, width: width, height: primaryTimelineHeight,
                                       viewport: clampedTimelineVisibleDocumentRange(width: width),
                                       overlayMarker: mainTrackDropX) {
                    EditorViewScope { mainClipTimeline(width: width, duration: duration) }
                        .editorTimelineEdits()
                }
                    .zIndex(primaryVisualTransferTarget == nil ? 0 : 10)
                if showsCameraSyncTimeline {
                    EditorViewScope { cameraSyncTimeline(width: width, duration: duration) }
                        .editorTimelineEdits()
                        .transition(.timelineLane)
                }
                if motionGroupFolded {
                    foldedMotionTimeline(width: width, duration: duration)
                        .transition(.timelineLane)
                }
                if showsZoomTimeline {
                    EditorViewScope { zoomTimeline(width: width, duration: duration) }
                        .editorTimelineEdits()
                        .transition(.timelineLane)
                }
                if showsScreenMotionTimeline {
                    EditorViewScope {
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
                    EditorViewScope {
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
                    EditorViewScope { addedLaneTimeline(lane, width: width, duration: duration) }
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

            EditorViewScope {
                NativeTimelineHoverGuideView(
                    location: timelineHoverLocation,
                    scrollView: timelineScrollView,
                    duration: duration,
                    canvasHeight: timelineCanvasHeight,
                    badgeY: timelineScaleHeight - 22,
                    isEnabled: gestureOwnership.activeIntent == nil
                        && hoveredCut == nil && draggedPrimarySegmentID == nil && isHoverPreviewEnabled
                )
            }
            .frame(width: width, height: timelineDocumentHeight)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .zIndex(10)

            EditorViewScope { magneticGuide(width: width, duration: duration) }

            timelineToolOverlay(width: width, duration: duration)

        }
        .frame(width: width, height: timelineDocumentHeight, alignment: .topLeading)
        .coordinateSpace(name: editorTimelineDocumentCoordinateSpace)
        .padding(.horizontal, TimelineAxis.inset)
        .onDrop(of: EditorMediaDrag.types, delegate: TimelineMediaDropDelegate(
            inspect: { item, audio in recordingDropPreview.begin(item: item,
                project: editorStore.project, durations: sourceDurations, isAudio: audio) },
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
        let visibleTimeRange = EditorTimelineViewportPresentation.bufferedTimeRange(
            documentWidth: width,
            duration: duration,
            visibleRange: visibleRange
        )
        return ZStack(alignment: .topLeading) {
            // Moving a marker should refresh only the ruler buttons.
            EditorViewScope {
                rulerInput(width: width, duration: duration, visibleRange: visibleTimeRange)
                    .frame(width: TimelineAxis.documentWidth(width), height: timelineScaleHeight)
                    .frame(width: width)
            }
            EditorViewScope {
                TimelineRulerSelection(bands: rulerSelection(), viewport: preparedRange,
                                       pointsPerSecond: width / max(duration, 0.001))
                    .frame(height: timelineScaleHeight)
            }
            // The ruler is a small, viewport-bounded drawing. Rendering it in
            // the current display pass avoids the blank asynchronous frame
            // that used to appear while its size changed during zoom.
            TimelineLaneDrawing(content: EditorRulerTicks(
                width: width, duration: duration, preparedRange: preparedRange))
            .equatable()
            .frame(width: max(preparedRange.upperBound - preparedRange.lowerBound, 1),
                   height: timelineScaleHeight - timelineMarkerHeight)
            .offset(x: preparedRange.lowerBound, y: timelineMarkerHeight)
            .allowsHitTesting(false)
            TimelinePreviewStrip(cache: playbackController.timelinePreviews, viewport: preparedRange,
                                 pointsPerSecond: width / max(duration, 0.001))
                .offset(x: preparedRange.lowerBound, y: timelineScaleHeight - 5)
            if let cutX {
                TimelineGlyph(kind: .cut, size: 16)
                    .font(.appUI(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(EditorTheme.accent))
                    .offset(x: cutX - 9, y: timelineScaleHeight - 20)
                    .allowsHitTesting(false)
                    .zIndex(31)
            }
        }
        .frame(width: width, height: timelineScaleHeight)
    }

    func clampedTimelineVisibleDocumentRange(width: CGFloat) -> ClosedRange<CGFloat> {
        let document = timelineScrollView?.documentView as? NativeTimelineDocument
        let useLayoutWidth = document?.mediaInset == TimelineAxis.inset && document?.isProjecting == false
        return EditorTimelineViewportPresentation.visibleDocumentRange(
            documentWidth: width,
            nativeVisibleRect: timelineScrollView?.timelineVisibleMediaRect,
            fallback: timelineVisibleDocumentRange,
            layoutZoom: useLayoutWidth ? settledZoom : nil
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
        if hoveredCut != nil { hoveredCut = nil }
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
        // The native clip view can move within the existing buffer for free.
        // Beyond it, defer rebuilding interactive rows until scrolling stops.
        guard currentBucket != nextBucket else { return }
        if let document = scrollView.documentView as? NativeTimelineDocument,
           document.projectPan(from: timelineVisibleDocumentRange, to: visible) { return }
        timelineVisibleDocumentRange = next
    }

    func removeTimelineBoundsObservation() {
        timelineViewportUpdate.cancel()
        if let timelineBoundsObservation {
            NotificationCenter.default.removeObserver(timelineBoundsObservation)
            self.timelineBoundsObservation = nil
        }
    }

    func handleRulerPointer(
        _ event: NSEvent, at point: CGPoint, width: CGFloat, duration: TimeInterval,
        marker: EditorRecordingMarker? = nil
    ) {
        if event.type == .leftMouseDown {
            let progress = min(max(playbackController.outputTime / max(duration, 0.001), 0), 1)
            // The drawing range can still be on its initial bucket during attachment.
            let visibleRange = timelineScrollView.flatMap { scroll -> ClosedRange<CGFloat>? in
                let bounds = scroll.timelineVisibleMediaRect
                return bounds.width > 1 ? bounds.minX...bounds.maxX : nil
            } ?? (0...width)
            if let marker { selectRecordingMarker(marker) }
            else if editorStore.timelineMarkerSelection != nil { editorStore.timelineMarkerSelection = nil }
            rulerPress = EditorTimelineRulerPress(
                start: point, playheadX: CGFloat(progress) * width, visibleRange: visibleRange,
                marker: marker, event: event, markerHeight: timelineMarkerHeight
            )
            return
        }

        // A structural edit, Escape or deactivation can retire this press.
        guard let press = rulerPress else { return }
        let ended = event.type == .leftMouseUp
        defer { if ended { rulerPress = nil } }
        let intent = gestureOwnership.activeIntent
        if let marker = press.marker {
            handleMarkerPointer(press, marker: marker, at: point, width: width, duration: duration,
                                ended: ended, modifiers: event.modifierFlags)
            return
        }
        // Resolve the modifier state of this exact mouse event. During a
        // delayed mouse-up the physical keys may already have changed.
        func rulerTime(atX x: CGFloat) -> TimeInterval {
            let time = EditorTimelineMath.clampedTime(atX: Double(x), width: Double(width), duration: duration)
            let target = magneticTime(time, width: width, duration: duration, modifiers: event.modifierFlags)
            return timelineSnap.targetTime == nil ? snappedTimelineTime(target) : target
        }
        if intent == nil && !Self.isTimelinePointerDrag(from: press.start, to: point) {
            guard ended else { return }
            if press.canToggleMarker {
                timelineSnap.reset()
                defer { timelineSnap.reset() }
                toggleRecordingMarker(at: rulerTime(atX: press.start.x))
            } else if press.playheadOffset == nil, beginTimelineGesture(.scrub) {
                if !press.extendsSelection, editorStore.selectedKeyboardID == nil { clearTimelineSelection() }
                playbackController.seek(to: rulerTime(atX: point.x), pausing: true)
                endTimelineGesture(.scrub)
            }
            return
        }

        // An acquired gesture owns every subsequent event, including mouse-up
        // outside the ruler. Never issue a speculative seek to undo it later.
        guard let drag = intent ?? press.initialDrag(to: point, scaleHeight: timelineScaleHeight, ended: ended) else { return }
        if drag == .marquee {
            updateTimelineMarquee(from: press.start, to: point, width: width, duration: duration,
                                  extending: press.extendsSelection)
            if ended { finishTimelineBackgroundPress(from: press.start, to: point, width: width, duration: duration) }
            return
        }
        guard drag == .scrub else { return }
        guard beginTimelineGesture(.scrub) else { return }
        let x = point.x + (press.playheadOffset ?? 0)
        playbackController.updateScrubbing(to: rulerTime(atX: x))
        if ended {
            playbackController.endScrubbing()
            endTimelineGesture(.scrub)
        }
    }
}

/// Keep token-by-token changes out of the timeline layout.
private struct TimelineAssistantButton: View {
    let compact: Bool
    @State private var running = false
    @State private var stopping = false

    var body: some View {
        HStack(spacing: 1) {
            Button { EditorMenuBridge.shared.showAssistantRequest.send() } label: {
                Group {
                    if running {
                        AssistantCompactStatus(work: AgentChatModel.shared.work, compact: compact)
                    } else {
                        HStack(spacing: 6) {
                            AppLineIcon(kind: .sparkle, size: 17).foregroundStyle(EditorTheme.focus)
                            if !compact {
                                Text(appLocalized("AI 剪辑"))
                                    .font(.appUI(size: 12.5, weight: .semibold)).lineLimit(1)
                                    .foregroundStyle(EditorTheme.primaryText)
                            }
                        }
                    }
                }
                .padding(.horizontal, 6).frame(height: 28).contentShape(Rectangle())
            }
            .buttonStyle(EditorTimelineControlButtonStyle())
            .help(appLocalized(running ? "查看工作过程" : "告诉助手你想怎么剪辑"))
            .accessibilityLabel(appLocalized("AI 剪辑"))
            .accessibilityIdentifier("editor.timeline.assistant")
            if running {
                Button { AgentChatModel.shared.stop() } label: {
                    AppLineIcon(kind: .stop, size: 12).foregroundStyle(EditorTheme.focus)
                        .frame(width: 24, height: 26).contentShape(Rectangle())
                }
                .buttonStyle(EditorTimelineControlButtonStyle())
                .disabled(stopping)
                .help(appLocalized("停止")).accessibilityLabel(appLocalized("停止"))
                .transition(.scale(scale: 0.7).combined(with: .opacity))
            }
        }
        .background(EditorTheme.focus.opacity(running ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 9))
        .animation(SpringMotion.snappy, value: running)
        .onReceive(AgentChatModel.shared.$isRunning.removeDuplicates()) { running = $0 }
        .onReceive(AgentChatModel.shared.$isStopping.removeDuplicates()) { stopping = $0 }
    }
}
