import AppKit
import RecorderCore
import SwiftUI

extension EditorView {
    func editorStage(size: CGSize, layout: EditorWorkspaceLayout) -> some View {
        let inset = layout.value(regular: 28, compact: 16)
        let barHeight: CGFloat = EditorCanvasBarMetrics.height + EditorCanvasBarMetrics.progressHitHeight
        let barGap: CGFloat = EditorCanvasBarMetrics.gap * 2
        var workspaceCanvas = editorStore.previewProject.canvas
        if isCropping {
            workspaceCanvas.aspectRatio = .adaptive
            workspaceCanvas.crop = .full
        }
        let stageSourceSize = isCropping
            ? mediaSession.cropDisplaySize(sourceID: cropSourceID, segmentID: EditorCropScope.shared.segmentID)
            : mediaSession.primarySourceDisplaySize
        let targetRatio = EditorWorkspaceGeometry.aspectRatio(canvas: workspaceCanvas, sourceSize: stageSourceSize)
        let aspectInput = EditorStageAspectInput(
            ratio: targetRatio,
            isCropping: isCropping,
            sourceSize: stageSourceSize
        )
        // One clock drives the shape change: the stage frame and the rendered
        // canvas read the same interpolated ratio on every display frame, so
        // the picture reflows continuously in both directions. Paused (no
        // per-frame work) whenever no morph is running.
        return TimelineView(.animation(paused: canvasAspectMorph == nil)) { timeline in
            let ratio = EditorCanvasAspectMorph.displayed(
                target: aspectInput,
                settled: settledStageAspect,
                morph: canvasAspectMorph,
                at: timeline.date
            )
            editorStageContent(
                size: size,
                inset: inset,
                barHeight: barHeight,
                barGap: barGap,
                ratio: ratio,
                transientAspect: ratio == targetRatio ? nil : ratio
            )
        }
        .onChange(of: aspectInput, initial: true) { old, new in
            beginCanvasAspectMorph(from: old, to: new)
        }
        .transaction(value: targetRatio) { $0.animation = nil }
    }

    func beginCanvasAspectMorph(from old: EditorStageAspectInput, to new: EditorStageAspectInput) {
        defer { settledStageAspect = new }
        guard let settled = settledStageAspect, settled.morphs(to: new), settled.ratio != new.ratio else {
            canvasAspectMorph = nil
            return
        }
        let now = Date()
        // Retargeting mid-flight starts from the shape on screen right now.
        let from = canvasAspectMorph?.value(at: now) ?? settled.ratio
        let morph = EditorCanvasAspectMorph(from: from, to: new.ratio, start: now)
        canvasAspectMorph = morph
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(EditorCanvasAspectMorph.duration))
            if canvasAspectMorph?.id == morph.id { canvasAspectMorph = nil }
        }
    }

    private func clearStageSelection() {
        guard !isCropping else { return }
        if editorStore.cameraSyncSelection != nil { playbackController.cancelCameraSyncAudition() }
        editorStore.clearWorkspaceSelection()
        playbackController.endHoverPreview()
    }

    func editorStageContent(
        size: CGSize,
        inset: CGFloat,
        barHeight: CGFloat,
        barGap: CGFloat,
        ratio: CGFloat,
        transientAspect: CGFloat?
    ) -> some View {
        let availableWidth = max(size.width - inset * 2, 0)
        let availableHeight = max(size.height - inset * 2 - barHeight - barGap, 120)
        let canvasWidth = min(max(availableWidth, 160), availableHeight * ratio)
        let canvasHeight = canvasWidth / ratio
        return ZStack {
            EditorTheme.stage
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(perform: clearStageSelection)
            if showsQuickPrompt {
                VStack {
                    EditorQuickPrompt(
                        onSend: {
                            showsQuickPrompt = false
                            EditorLibraryPanel.remember(.ai)
                            if !showsLibraryPanel { performWorkspaceReflow { showsLibraryPanel = true } }
                        },
                        onClose: { withAnimation(SpringMotion.fade) { showsQuickPrompt = false } }
                    )
                    .padding(.top, 16)
                    Spacer()
                }
                .transition(.opacity.combined(with: .offset(y: -6)))
                .zIndex(3)
            }
            VStack(spacing: EditorCanvasBarMetrics.gap) {
                previewArea(transientAspect: transientAspect)
                    .frame(width: canvasWidth, height: canvasHeight)
                    .clipped()
                    .overlay {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .strokeBorder(EditorTheme.islandOutline, lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                    .overlay { EditorConsoleHUDOverlay() }
                    // Previewing one asset takes over the monitor; the
                    // programme must not go on playing behind it.
                    .overlay { EditorAssetMonitorOverlay() }
                    .onChange(of: EditorAssetMonitor.shared.isPreviewing) { _, previewing in
                        if previewing { playbackController.pause() }
                    }
                    .overlay(alignment: .top) {
                        if let undoToast {
                            EditorUndoToastView(toast: undoToast)
                                .id(undoToast.id)
                                .padding(.top, 12)
                                .transition(.opacity)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if let message = stylePresetAppliedNotice {
                            HStack(spacing: 10) {
                                AppLineIcon(kind: .check, size: 14).foregroundStyle(EditorTheme.accent)
                                Text(message).font(.appUI(size: 12)).lineLimit(2)
                                if stylePresetAppliedRevision == editorStore.revision, canUndo {
                                    Button("撤销") { undoManager?.undo(); stylePresetAppliedNotice = nil }.buttonStyle(.editorGhost)
                                }
                                Button { stylePresetAppliedNotice = nil } label: {
                                    AppLineIcon(kind: .close, size: 12).frame(width: 20, height: 24).contentShape(Rectangle())
                                }.buttonStyle(.editorGhost).accessibilityLabel("关闭提示")
                            }.padding(.horizontal, 11).padding(.vertical, 7)
                                .background(EditorTheme.panelRaised, in: RoundedRectangle(cornerRadius: 9))
                                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(EditorTheme.hairline, lineWidth: 1))
                                .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
                                .padding(.horizontal, 12).padding(.bottom, 14).transition(.opacity)
                        }
                    }
                    .animation(.easeInOut(duration: 0.18), value: stylePresetAppliedNotice)
                    .animation(SpringMotion.fade, value: undoToast?.id)
                    // Clipping trims pixels, not the hit regions of enlarged
                    // screen/camera overlays. Fence them inside the monitor.
                    .contentShape(Rectangle())
                // The one thin progress line between the picture and the
                // transport: the accent shows what has played; drag to seek.
                Group {
                    if assetMonitor.isPreviewing, !isCropping {
                        EditorAssetPreviewProgress(playback: assetMonitor.playback)
                    } else {
                        NativeMonitorProgressView(
                            playbackController: playbackController,
                            duration: transportDuration
                        )
                        .padding(.horizontal, 2)
                        .help(appLocalized("拖动定位"))
                    }
                }
                .frame(width: canvasWidth, height: EditorCanvasBarMetrics.progressHitHeight)
                canvasBar(canvasWidth: canvasWidth, availableWidth: availableWidth)
                    .firstUseTourTarget("editor.canvasbar", in: .editor, highlight: .rounded(EditorInterfaceRadius.group))
                    .zIndex(1)
            }
            .frame(width: size.width, height: size.height)
        }
    }

    func refreshUndoAvailability() {
        let undo = undoManager?.canUndo == true || editorStore.hasPendingAgentUndoChanges
        let redo = undoManager?.canRedo == true
        if canUndo != undo { canUndo = undo }
        if canRedo != redo { canRedo = redo }
    }

    func presentUndoToast(redo: Bool, actionName: String) {
        let id = (undoToast?.id ?? 0) + 1
        undoToast = EditorUndoToast(id: id, isRedo: redo, actionName: actionName)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1400))
            if undoToast?.id == id { undoToast = nil }
        }
    }

    /// Every workspace divider behaves the same: drag writes memory only and
    /// freezes the canvas raster, release persists, double-click restores.
    func beginSplitterDrag() {
        workspaceReflowTask?.cancel()
        if !isWorkspaceReflowing { isWorkspaceReflowing = true }
    }

    /// A divider can lose its mouse-up when the editor resigns key. Settle
    /// the last visible size once, whichever callback arrives first.
    func endSplitterDrag() {
        guard libraryResizeOrigin != nil || inspectorResizeOrigin != nil || timelineResizeOrigin != nil else { return }
        EditorDragFrameCoalescer.shared.flush()
        if let libraryResizeDraft { libraryPanelWidth = libraryResizeDraft }
        if let inspectorResizeDraft { inspectorWidth = inspectorResizeDraft }
        if let timelineHeightDraft { userTimelineHeight = timelineHeightDraft }
        libraryResizeDraft = nil
        inspectorResizeDraft = nil
        timelineHeightDraft = nil
        libraryResizeOrigin = nil
        inspectorResizeOrigin = nil
        timelineResizeOrigin = nil
        workspaceReflowTask?.cancel()
        workspaceReflowTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            isWorkspaceReflowing = false
        }
    }

    func instantly(_ change: () -> Void) {
        var instant = Transaction(animation: nil)
        instant.disablesAnimations = true
        withTransaction(instant, change)
    }

    /// Drag the library's right edge to resize it (240–480 pt). The floor is
    /// what the panel's own tab row needs; below it the header would clip.
    var libraryResizeHandle: some View {
        Color.clear
            .frame(width: 8)
            .contentShape(Rectangle())
            .editorCursor(.resizeLeftRight)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        beginSplitterDrag()
                        let origin = libraryResizeOrigin ?? libraryResizeDraft ?? libraryPanelWidth
                        libraryResizeOrigin = origin
                        let nextWidth = min(max(origin + value.translation.width, 240), 480)
                        EditorDragFrameCoalescer.shared.submit {
                            instantly { libraryResizeDraft = nextWidth }
                        }
                    }
                    .onEnded { _ in endSplitterDrag() }
            )
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                instantly {
                    libraryResizeDraft = nil
                    libraryPanelWidth = 280
                }
            })
            .help(appLocalized("拖动调整宽度，双击恢复默认"))
            .offset(x: 4)
    }

    /// Drag the inspector's left edge to resize it.
    var inspectorResizeHandle: some View {
        Color.clear
            .frame(width: 8)
            .contentShape(Rectangle())
            .editorCursor(.resizeLeftRight)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        beginSplitterDrag()
                        let origin = inspectorResizeOrigin ?? inspectorResizeDraft ?? inspectorWidth
                        inspectorResizeOrigin = origin
                        let nextWidth = Double(EditorInspectorSizing.clampedContentWidth(
                            CGFloat(origin) - value.translation.width))
                        EditorDragFrameCoalescer.shared.submit {
                            instantly { inspectorResizeDraft = nextWidth }
                        }
                    }
                    .onEnded { _ in endSplitterDrag() }
            )
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                instantly {
                    inspectorResizeDraft = nil
                    inspectorWidth = Double(EditorInspectorSizing.defaultContentWidth)
                }
            })
            .help(appLocalized("拖动调整宽度，双击恢复默认"))
            .offset(x: -4)
    }

    var resolvedInspectorWidth: CGFloat {
        EditorInspectorSizing.clampedContentWidth(CGFloat(inspectorResizeDraft ?? inspectorWidth))
    }

    func editorInspectorColumn() -> some View {
        // Freeze the width passed into `EditorInspectorView` during active
        // splitter dragging so `.equatable()` skips diffing the 2,200-line
        // inspector tree on every drag pixel; the outer container clips smoothly
        // and commits the exact width once on release.
        let stableContentWidth = EditorInspectorSizing.clampedContentWidth(CGFloat(inspectorWidth))
        return GeometryReader { column in
            VStack(spacing: 0) {
                // EditorInspectorView only branches on `contentHeight < 340`;
                // passing a discrete threshold avoids diffing the entire
                // inspector on every vertical pixel during window resize.
                editorInspector(
                    contentWidth: stableContentWidth,
                    contentHeight: column.size.height < 340 ? 300 : 800
                )
                .frame(maxHeight: .infinity, alignment: .top)
                .firstUseTourTarget("editor.inspector", in: .editor, highlight: .rounded(0))
            }
        }
        .frame(width: resolvedInspectorWidth)
        .background(EditorTheme.panelSurface)
        .clipped()
    }

    var projectMenu: some View {
        EditorActionMenu(title: "项目", items: [
            .action("打开项目…") { hostActions.openProject() },
            .action("在 Finder 中显示项目包") { hostActions.revealProjectInFinder() },
            .action("打开导出文件夹") { AppPreferences.openFolderInFinder(AppPreferences.exportDirectoryURL) },
            .separator,
            .action("导出项目源文件…", isEnabled: context.media.source != nil) { hostActions.exportProjectSourceMedia() },
            .separator,
            .action("键盘快捷键") { showsShortcutCheatsheet = true }
        ]) {
            AppLineIcon(kind: .chevronDown, size: 10)
                .foregroundStyle(EditorTheme.secondaryText)
                .frame(width: 22, height: 28)
        }
        .disabled(isCropping)
        .accessibilityIdentifier("editor.project.menu")
    }

    /// The title bar: project identity and history on the left, scene and
    /// app actions on the right, and the one solid action — Export — last.
    /// It leaves room for the native traffic lights and stays one flat band.
    func editorToolbar(layout: EditorWorkspaceLayout) -> some View {
        ZStack {
            EditorWindowChromeInteraction().accessibilityHidden(true)
            HStack(spacing: 4) {
                HStack(spacing: 0) {
                    titleEditor
                    projectMenu
                }
                .frame(maxWidth: layout.value(regular: 420, compact: 260), alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
                persistenceIndicator
                EditorToolbarDivider()
                Button { editorStore.prepareForUserUndoOrRedo(); undoManager?.undo() } label: {
                    EditorToolbarIconSurface(systemName: "arrow.uturn.backward")
                }
                .buttonStyle(EditorToolbarPressButtonStyle())
                .disabled(isCropping || !canUndo)
                .help("撤销（⌘Z）").accessibilityLabel("撤销")
                Button { editorStore.prepareForUserUndoOrRedo(); undoManager?.redo() } label: {
                    EditorToolbarIconSurface(systemName: "arrow.uturn.forward")
                }
                .buttonStyle(EditorToolbarPressButtonStyle())
                .disabled(isCropping || !canRedo)
                .help("重做（⌘⇧Z）").accessibilityLabel("重做")
                Spacer(minLength: 16)
                stylePresetControl()
                    .disabled(isCropping || isSavingStylePreset)
                    .help("保存或复用完整场景配置")
                EditorAppearanceToggleButton()
                Button { AppSettingsWindowController.shared.show() } label: {
                    EditorToolbarIconSurface(systemName: "gearshape")
                }
                .buttonStyle(EditorToolbarPressButtonStyle())
                .help("设置（⌘,）").accessibilityLabel("设置")
                .accessibilityIdentifier("editor.app-settings")
                Button { hostActions.deleteProject() } label: {
                    EditorToolbarIconSurface(systemName: "trash")
                }
                .buttonStyle(EditorToolbarPressButtonStyle())
                .disabled(isCropping || isEditingTitle)
                .help("删除当前项目…")
                .accessibilityLabel("删除当前项目")
                .accessibilityIdentifier("editor.project.delete")
                EditorToolbarDivider()
                EditorExportPreferencesButton(context: context, store: editorStore, media: mediaSession,
                    playback: playbackController, session: exportPreferences,
                    suppressHint: isCropping || showsExportSheet || showsScenePresetPopover || isNamingStylePreset
                        || showsShortcutCheatsheet || pendingRecordingImport != nil || assetMonitor.previewing != nil
                        || isEditingTitle || pendingStylePreset != nil || stylePresetNotice != nil || hostActions.errorMessage != nil)
                    .disabled(isCropping)
                    .zIndex(1)
                Button { presentExport(scope: .fullProject) } label: {
                    HStack(spacing: 6) {
                        AppLineIcon(kind: .share, size: 14)
                        Text("导出")
                    }
                }
                .buttonStyle(EditorPrimaryPillButtonStyle())
                .background(EditorPopoverCompanion.Marker(companion: exportPreferences.companion))
                .disabled(isCropping)
                .help(appLocalized(isCropping ? "请先完成或取消裁切" : "导出成片（⌘E）"))
                .accessibilityLabel("导出")
                .firstUseTourTarget("editor.export", in: .editor, highlight: .rounded(8))
            }
            .padding(.leading, 78)
            .padding(.trailing, 12)
        }
        .frame(height: EditorChromeMetrics.titleBarHeight)
        .background(EditorTheme.chromeBar)
    }

    /// The canvas bar sits flush under the picture in three fixed groups:
    /// what is on the canvas (ratio, crop, add) on the left, transport in the
    /// centre, time and preview quality on the right. Cropping swaps only the
    /// left group, so the playhead stays reachable while framing. Previewing a
    /// bin file swaps all three: the one bar under the monitor always drives
    /// whatever the monitor is showing.
    func canvasBar(canvasWidth: CGFloat, availableWidth: CGFloat) -> some View {
        let layout = EditorMonitorBarLayout(canvasWidth: canvasWidth, availableWidth: availableWidth)
        return ScrollView(.horizontal) {
            Group {
                if let previewing = assetMonitor.previewing, !isCropping {
                    layout {
                        EditorAssetPreviewBarLeading(previewing: previewing)
                        HStack(spacing: 0) {
                            // Still images leave the transport slot empty.
                            EditorAssetPreviewBarCenter(playback: assetMonitor.playback)
                        }
                        EditorAssetPreviewBarTrailing(playback: assetMonitor.playback) {
                            assetMonitor.returnToProgramme()
                        }
                    }
                } else {
                    layout {
                        programmeBarLeading
                        transportButtons
                        HStack(spacing: 10) {
                            transportTime
                            if !isCropping {
                                EditorPreviewQualityToggle(mode: $previewResolutionMode)
                            }
                        }
                    }
                }
            }
            .frame(minWidth: availableWidth)
            .background { Color.clear.contentShape(Rectangle()).onTapGesture(perform: clearStageSelection) }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .frame(width: availableWidth, height: EditorCanvasBarMetrics.height)
        .transaction(value: isCropping) { $0.animation = nil }
    }

    var programmeBarLeading: some View {
        HStack(spacing: 2) {
            previewControls
            if !isCropping {
                EditorActionMenu(title: "添加到画面", items: [
                    .action("柔化或突出", systemImage: "camera.metering.spot") { addMosaicAtPlayhead() },
                    .action("导入贴图…", systemImage: "photo.badge.plus") { addStickerAtPlayhead() },
                    .action("粘贴图片", systemImage: "doc.on.clipboard", isEnabled: canPasteOverlayImage) { addPastedSticker() }
                ]) {
                    EditorMonitorBarButtonSurface(accessibilityTitle: "添加到画面") {
                        HStack(spacing: 6) {
                            AppLineIcon(kind: .plus, size: 16)
                            Text("添加")
                        }
                    }
                }
                .disabled(transportDuration <= 0)
            }
        }
    }

    var transportFrameDuration: TimeInterval {
        let sourceID = mediaSession.sourceID(at: playbackController.outputTime)
        return 1 / Double(max(editorStore.project.captureFrameRate(for: sourceID).rawValue, 1))
    }

    func stepTransport(byFrames frames: Int) {
        let duration = max(transportDuration, 0)
        let target = min(max(playbackController.outputTime + Double(frames) * transportFrameDuration, 0), duration)
        playbackController.seek(to: target, pausing: true)
    }

    var transportButtons: some View {
        HStack(spacing: 6) {
            Button { stepTransport(byFrames: -1) } label: {
                EditorMonitorBarButtonSurface(accessibilityTitle: "上一帧", iconOnly: true) {
                    AppLineIcon(kind: .previousFrame, size: 16)
                }
            }
            .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 8, showsHover: false))
            .help("上一帧（←；Shift+← 移动 5 帧）")
            .accessibilityLabel("上一帧")
            // The one solid control: an ink disc, the glyph in the panel tone.
            Button { playbackController.togglePlayback() } label: {
                AppLineIcon(kind: playbackController.isPlaying ? .pause : .play, size: 18)
                    .foregroundStyle(EditorTheme.onAccent)
                    .frame(width: 40, height: 40)
                    .background(EditorTheme.platinumAccent, in: Circle())
            }
            .buttonStyle(EditorMonitorPlayButtonStyle())
            .onHover { inside in if inside { playbackController.anticipatePlayback() } }
            .disabled(!playbackController.canPlay)
            .help(appLocalized(playbackController.isPlaying ? "暂停（空格）" : "播放（空格）"))
            .accessibilityLabel(appLocalized(playbackController.isPlaying ? "暂停" : "播放"))
            Button { stepTransport(byFrames: 1) } label: {
                EditorMonitorBarButtonSurface(accessibilityTitle: "下一帧", iconOnly: true) {
                    AppLineIcon(kind: .nextFrame, size: 16)
                }
            }
            .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 8, showsHover: false))
            .help("下一帧（→；Shift+→ 移动 5 帧）")
            .accessibilityLabel("下一帧")
        }
    }

    var transportDuration: TimeInterval {
        mediaSession.displayDuration(for: editorStore.project.timeline.sourceSequence)
    }

    var transportTime: some View {
        let total = transportDuration
        let duration = Self.transportTimestamp(total)
        return HStack(spacing: 4) {
            // Reserve enough digits for the whole programme without laying out the bar on each tick.
            Text(duration)
                .hidden()
                .fixedSize()
                .frame(minWidth: 70, minHeight: 20)
                .overlay { NativePlaybackTimeView(playbackController: playbackController, duration: total) }
            Text("/ " + duration)
                .foregroundStyle(EditorTheme.tertiaryText)
                .fixedSize()
        }
        .font(.system(size: 14, weight: .medium, design: .monospaced))
    }

    static func transportTimestamp(_ time: TimeInterval) -> String {
        let centiseconds = max(Int((max(time, 0) * 100).rounded(.down)), 0)
        return String(format: "%02d:%02d.%02d", centiseconds / 6_000, (centiseconds / 100) % 60, centiseconds % 100)
    }

    @ViewBuilder
    var persistenceIndicator: some View {
        let state = EditorPersistenceBadgeState(
            status: hostActions.persistenceStatus, hasDraft: editorStore.interaction != nil
        )
        if case let .failed(message) = hostActions.persistenceStatus {
            Button {
                hostActions.reportError(String(format: appLocalized("自动保存失败：%@"), message))
            } label: {
                EditorPersistenceBadge(state: state)
            }
            .buttonStyle(.editorToolbarPress)
            .help("自动保存失败：\(message)；点击查看")
            .accessibilityLabel("查看自动保存失败原因")
        } else {
            EditorPersistenceBadge(state: state)
        }
    }

    @ViewBuilder
    var titleEditor: some View {
        if isEditingTitle {
            TextField(appLocalized("项目名称"), text: $titleDraft)
                .textFieldStyle(.plain).font(.appUI(size: 13, weight: .medium))
                .tint(nil)
                .padding(.horizontal, 8).frame(height: 28)
                .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
                .background(EditorTextInputRegionAnchor(region: titleInputRegion))
                .overlay {
                    RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous)
                        .strokeBorder(EditorTheme.selectionTint.opacity(0.5))
                        .allowsHitTesting(false)
                }
                .focused($titleFieldFocused)
                .accessibilityLabel(appLocalized("项目名称"))
                .accessibilityIdentifier("editor.project.title-input")
                .onSubmit(commitTitleEdit)
                .onExitCommand(perform: cancelTitleEdit)
                .onChange(of: titleFieldFocused) { _, focused in
                    if !focused { commitTitleEdit() }
                }
        } else {
            Button {
                titleDraft = context.projectIdentity.titleDraft(for: editorStore.project.title)
                isEditingTitle = true
                titleFieldFocused = true
            } label: {
                Text(projectDisplayTitle)
                    .font(.appUI(size: 13, weight: .semibold))
                    .foregroundStyle(EditorTheme.primaryText)
                    .lineLimit(1).truncationMode(.middle)
                    .padding(.horizontal, 8).frame(height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: EditorInterfaceRadius.control))
            .accessibilityLabel("重命名项目").accessibilityValue(projectDisplayTitle)
            .help("点击重命名项目")
        }
    }

    var projectDisplayTitle: String {
        context.projectIdentity.displayTitle(for: editorStore.project.title)
    }

    var previewControls: some View {
        HStack(spacing: 4) {
            if cropPresentation.toolbarMode == .cropControls {
                EditorCropTransportControls(
                    canReset: cropDraftBinding.wrappedValue.clamped() != .full,
                    onReset: resetCrop,
                    onCancel: discardCrop,
                    onConfirm: confirmCrop
                )
            } else {
                EditorCanvasRatioSelector(canvas: Binding(
                    get: { editorStore.project.canvas },
                    set: { value in
                        guard cropPresentation.permits(.changeCanvasAspectRatio) else { return }
                        performEditorCommand {
                            try editorStore.replaceCanvas(with: value, actionName: "调整画布比例")
                        }
                    }))
                    .accessibilityIdentifier("editor.canvas.aspect-ratio")

                Button { beginCrop() } label: {
                    EditorMonitorBarButtonSurface(accessibilityTitle: "裁切") {
                        HStack(spacing: 6) {
                            AppLineIcon(kind: .crop, size: 16)
                            Text("裁切")
                        }
                    }
                }
                .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 8, showsHover: false))
                .accessibilityIdentifier("editor.crop.begin")
                .help("直接拖动八个控制点裁切素材；按 Esc 取消")
            }
        }
    }

    func previewArea(transientAspect: CGFloat?) -> some View {
        ZStack(alignment: .topTrailing) {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    guard cropPresentation.canvasMode != .cropEditor else { return }
                    previewCanvasFocused = true
                    editorStore.selection = .canvas
                }
            CanvasPreview(
                editorStore: editorStore,
                mediaSession: mediaSession,
                playbackController: playbackController,
                renderProject: editorStore.previewProject,
                transientAspectRatio: transientAspect,
                previewResolutionMode: $previewResolutionMode,
                isCropping: cropPresentation.canvasMode == .cropEditor,
                isSplitterResizing: isWorkspaceReflowing || isWindowResizing,
                cropDraft: cropDraftBinding, cropSourceID: cropSourceID,
                wallpaperURLResolver: context.wallpaperURL,
                projectAssetURLResolver: context.projectAssetURL,
                assetRootURL: hostActions.projectPackageURL(),
                onCanvasFocused: { previewCanvasFocused = true },
                onError: hostActions.reportError
            )
            .focusable(true)
            .focused($previewCanvasFocused)
            .focusEffectDisabled()
            .onPasteCommand(of: [.image, .fileURL]) { _ in
                addPastedSticker()
            }

            ZStack(alignment: .topTrailing) {
                previewPreparationOverlay
                    .padding(14)
            }
            .animation(SpringMotion.fade, value: previewStatusKey)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: isPreviewUpdating) {
            isPreviewUpdateStatusRevealed = false
            guard isPreviewUpdating else { return }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            isPreviewUpdateStatusRevealed = true
        }
    }

    /// One value for the status card's single fade.
    var previewStatusKey: String {
        "\(mediaSession.lifecycle)|\(playbackController.lifecycle)|\(isPreviewUpdateStatusRevealed)"
    }

    var isPreviewUpdating: Bool {
        switch (mediaSession.lifecycle, playbackController.lifecycle) {
        case (_, .failed):
            false
        case (.preparing, _):
            mediaSession.prepared != nil
        case (.ready, .empty), (.ready, .preparing):
            playbackController.endpoints != nil || playbackController.hasPausedScreenFrame
        default:
            false
        }
    }

    @ViewBuilder
    var previewPreparationOverlay: some View {
        if isPreviewUpdating && !isPreviewUpdateStatusRevealed {
            EmptyView()
        } else {
            previewPreparationStatus
        }
    }

    @ViewBuilder
    var previewPreparationStatus: some View {
        switch (mediaSession.lifecycle, playbackController.lifecycle) {
        case (.ready, .ready):
            EmptyView()
        case (_, let .failed(message)):
            previewStatusCard(
                title: "预览准备失败",
                detail: message,
                systemImage: "exclamationmark.triangle.fill",
                showsProgress: false,
                isBlocking: true
            )
        case (.empty, _):
            previewStatusCard(
                title: "正在载入项目",
                detail: "",
                systemImage: nil,
                showsProgress: true,
                isBlocking: true
            )
        case (.preparing, _):
            previewStatusCard(
                title: mediaSession.prepared == nil ? "正在准备预览" : "正在更新预览",
                detail: "",
                systemImage: nil,
                showsProgress: true,
                isBlocking: mediaSession.prepared == nil
            )
        case (.failed, _):
            previewStatusCard(
                title: "预览准备失败",
                detail: mediaSession.errorMessage ?? "无法读取当前项目素材",
                systemImage: "exclamationmark.triangle.fill",
                showsProgress: false,
                isBlocking: true
            )
        case (.ready, .empty), (.ready, .preparing):
            previewStatusCard(
                title: !playbackController.hasPausedScreenFrame ? "正在准备预览" : "正在准备声音",
                detail: "",
                systemImage: nil,
                showsProgress: true,
                isBlocking: playbackController.endpoints == nil && !playbackController.hasPausedScreenFrame
            )
        }
    }

    func previewStatusCard(
        title: String,
        detail: String,
        systemImage: String?,
        showsProgress: Bool,
        isBlocking: Bool
    ) -> some View {
        return HStack(alignment: detail.isEmpty ? .center : .top, spacing: 10) {
            Group {
                if showsProgress {
                    ProgressView().controlSize(.small)
                } else {
                    AppLineIcon(kind: .warning, size: 14).foregroundStyle(RecorderStyle.amberInk)
                }
            }
            .frame(width: 16, height: 16)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(appLocalized(title))
                    .font(.appUI(size: 13, weight: .medium))
                    .foregroundStyle(EditorTheme.primaryText)
                if !detail.isEmpty {
                    Text(appLocalized(detail))
                        .font(EditorTypography.helper)
                        .foregroundStyle(EditorTheme.secondaryText)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: isBlocking ? 320 : 260, alignment: .leading)
        .fixedSize(horizontal: detail.isEmpty, vertical: false)
        .modifier(EditorFloatingSurface())
        .transition(.opacity)
        .frame(
            maxWidth: .infinity,
            maxHeight: .infinity,
            alignment: isBlocking ? .center : .topTrailing
        )
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(detail.isEmpty
            ? String(format: appLocalized("预览状态 · %@"), appLocalized(title))
            : String(format: appLocalized("预览状态 · %@，%@"), appLocalized(title), appLocalized(detail)))
        .accessibilityValue(appLocalized(showsProgress ? "处理中" : "需要注意"))
    }

    /// Pass actual layout inputs across the workspace boundary. The bindings
    /// and callbacks read live @State locations throughout this session.
    private struct TimelineInputs: Equatable {
        let session: EditorSessionID
        let store: ObjectIdentifier
        let media: ObjectIdentifier
        let playback: ObjectIdentifier
        let cameraSync: Bool
        let deactivation: UInt64
        let height: CGFloat
        let layout: EditorWorkspaceLayout
        let tracks: EditorTimelineTrackVisibility
        let canUndo: Bool
        let canRedo: Bool
        let resizing: Bool
    }

    func timeline(panelHeight: CGFloat, layout: EditorWorkspaceLayout) -> some View {
        let inputs = TimelineInputs(
            session: context.id, store: ObjectIdentifier(editorStore), media: ObjectIdentifier(mediaSession),
            playback: ObjectIdentifier(playbackController), cameraSync: isCameraSyncEditing && selectedInspector == .camera,
            deactivation: windowDeactivationRevision, height: panelHeight, layout: layout,
            tracks: timelineTrackVisibility, canUndo: canUndo, canRedo: canRedo, resizing: isWorkspaceReflowing || isWindowResizing
        )
        return EditorTimelineCell(key: inputs) {
            EditorTimelineView(
                context: context,
                editorStore: editorStore,
                mediaSession: mediaSession,
                playbackController: playbackController,
                isCameraSyncEditing: inputs.cameraSync,
                windowDeactivationRevision: inputs.deactivation,
                panelHeight: panelHeight,
                layout: layout,
                visibleTracks: timelineTrackVisibilityBinding,
                canUndo: inputs.canUndo, canRedo: inputs.canRedo,
                onError: hostActions.reportError,
                isLayoutTransitioning: inputs.resizing,
                onPreferredHeightChange: updatePreferredTimelineHeight
            )
        }
        .equatable()
        .disabled(isCropping)
    }

    /// Drag the line above the timeline to give the picture or the tracks
    /// more room; double-click returns to automatic sizing.
    func timelineResizeHandle(current: CGFloat, maximum: CGFloat) -> some View {
        Color.clear
            .frame(height: 9)
            .contentShape(Rectangle())
            .editorCursor(.resizeUpDown)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        beginSplitterDrag()
                        let origin = timelineResizeOrigin ?? current
                        timelineResizeOrigin = origin
                        let nextHeight = Double(min(max(origin - value.translation.height, 150), maximum))
                        EditorDragFrameCoalescer.shared.submit {
                            instantly { timelineHeightDraft = nextHeight }
                        }
                    }
                    .onEnded { _ in endSplitterDrag() }
            )
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                performWorkspaceReflow {
                    timelineHeightDraft = nil
                    userTimelineHeight = 0
                }
            })
            .help(appLocalized("拖动调整时间线高度，双击恢复自动"))
    }

    func updatePreferredTimelineHeight(_ height: CGFloat, animated: Bool) {
        guard preferredTimelineHeight != height else { return }
        guard preferredTimelineHeight != nil, animated else {
            var transaction = Transaction()
            transaction.animation = nil
            withTransaction(transaction) { preferredTimelineHeight = height }
            return
        }
        performWorkspaceReflow { preferredTimelineHeight = height }
    }

    var timelineTrackVisibilityBinding: Binding<EditorTimelineTrackVisibility> {
        Binding(get: { timelineTrackVisibility }, set: { visibility in
            guard visibility != timelineTrackVisibility else { return }
            performWorkspaceReflow { timelineTrackVisibility = visibility }
        })
    }
}
