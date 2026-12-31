import AppKit
import RecorderCore
import SwiftUI

enum EditorTitleMetrics {
    // Leave one character of typing room. Replacing a selected name must
    // not collapse the field and move the confirmation button to the left.
    static func inputWidth(original: String, draft: String, limit: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        func width(_ text: String) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: font]).width
        }
        return min(limit, max(96, ceil(max(width(original), width(draft))) + 28))
    }
}

extension EditorView {
    func editorStage(size: CGSize, layout: EditorWorkspaceLayout) -> some View {
        let inset = monitorFocused ? 12 : layout.value(regular: 22, compact: 12)
        let stacked = EditorCanvasBarMetrics.stacked(width: size.width - inset * 2, focused: monitorFocused)
        var workspaceCanvas = editorStore.previewProject.canvas
        if isCropping {
            workspaceCanvas.aspectRatio = .adaptive
            workspaceCanvas.crop = .full
        }
        let stageSourceSize = isCropping
            ? editorStore.cropSession.sourceSize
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
                stacked: stacked,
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
        stacked: Bool,
        ratio: CGFloat,
        transientAspect: CGFloat?
    ) -> some View {
        let availableWidth = max(size.width - inset * 2, 0)
        let footerHeight = EditorCanvasBarMetrics.footerHeight(stacked: stacked)
        let availableHeight = max(size.height - (monitorFocused ? 8 : 20) - footerHeight, 40)
        let canvasWidth = min(max(availableWidth, 1), availableHeight * ratio)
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
                            editorStore.libraryPage = .ai
                            setBinVisible(true)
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
                        if showsCompositionGrid && !monitorFocused && !isCropping && !assetMonitor.isPreviewing {
                            EditorCompositionGrid().transition(.opacity)
                        }
                    }
                    .overlay {
                        if monitorFocused {
                            Color.clear.contentShape(Rectangle())
                                .onTapGesture(count: 2, perform: toggleFocusedMonitor)
                                .onTapGesture {
                                    playbackController.togglePlaybackFromUserIntent(for: editorStore.project.timeline.sourceSequence)
                                }
                        }
                    }
                    .overlay { EditorConsoleHUDOverlay() }
                    // Previewing one asset takes over the monitor; the
                    // programme must not go on playing behind it.
                    .overlay { EditorAssetMonitorOverlay() }
                    .onDrop(of: [EditorMediaDrag.stickerType], isTargeted: nil) { providers, point in
                        defer { EditorMediaDrag.endLocalDrag() }
                        guard !isCropping, !monitorFocused, canvasWidth > 0, canvasHeight > 0 else { return false }
                        let position = NormalizedPoint(x: min(1, max(0, point.x / canvasWidth)),
                                                       y: min(1, max(0, point.y / canvasHeight)))
                        return EditorMediaDrag.read(providers) { item in
                            if case let .sticker(id) = item { placeShelfSticker(id, at: position) }
                        }
                    }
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
                                if stylePresetAppliedRevision == editorStore.revision, history.canUndo {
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
                    .animation(SpringMotion.fade, value: stylePresetAppliedNotice)
                    .animation(SpringMotion.fade, value: undoToast?.id)
                    // Clipping trims pixels, not the hit regions of enlarged
                    // screen/camera overlays. Fence them inside the monitor.
                    .contentShape(Rectangle())
                    .modifier(EditorMonitorFit(width: canvasWidth, height: canvasHeight))
                    .padding(.horizontal, inset)
                // The one thin progress line between the picture and the
                // transport: the accent shows what has played; drag to seek.
                Group {
                    if assetMonitor.isPreviewing, !isCropping {
                        EditorAssetPreviewProgress(playback: assetMonitor.playback)
                    } else {
                        NativeMonitorProgressView(
                            playbackController: playbackController,
                            duration: isCropping ? editorStore.cropSession.duration : transportDuration,
                            clipStart: isCropping ? editorStore.cropSession.start : nil
                        )
                        .overlay {
                            if !isCropping { EditorMonitorMarkers(store: editorStore, media: mediaSession) }
                        }
                        .padding(.horizontal, 2)
                        .help(appLocalized(isCropping ? "在当前片段内定位" : "拖动定位"))
                    }
                }
                .frame(height: EditorCanvasBarMetrics.progressHitHeight)
                .padding(.horizontal, inset)
                // The video keeps its backing size during a window zoom. Its
                // controls must still fit the live space between the columns.
                monitorFooter
                    .padding(.horizontal, inset)
                    .firstUseTourTarget("editor.canvasbar", in: .editor, highlight: .rounded(EditorInterfaceRadius.group))
                    .zIndex(1)
            }
            .padding(.vertical, monitorFocused ? 4 : 10)
        }
    }

    func refreshUndoAvailability() {
        let undo = undoManager?.canUndo == true || editorStore.hasPendingAgentUndoChanges
        let redo = undoManager?.canRedo == true
        if history.canUndo != undo { history.canUndo = undo }
        if history.canRedo != redo { history.canRedo = redo }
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
        reflowGeneration &+= 1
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

    func panelLayout(width: CGFloat) -> EditorPanelLayout {
        EditorPanelLayout(width: width, rail: EditorLibraryRail.width,
            library: showsLibraryPanel ? CGFloat(libraryResizeDraft ?? libraryPanelWidth) : nil,
            inspector: showsInspector ? resolvedInspectorWidth : nil,
            preferBin: prefersBin && !isCropping)
    }

    var currentPanels: EditorPanelLayout {
        panelLayout(width: editorWindow?.contentView?.bounds.width ?? 1280)
    }

    func setBinVisible(_ visible: Bool) {
        guard visible != currentPanels.hasBin || editorStore.monitorMode.hidesSides else { return }
        performWorkspaceReflow {
            editorStore.monitorMode = .init()
            showsLibraryPanel = visible
            prefersBin = visible
        }
    }

    func toggleInspector() {
        let visible = editorStore.monitorMode.hidesSides || !currentPanels.hasInspector
        performWorkspaceReflow {
            editorStore.monitorMode = .init()
            showsInspector = visible
            prefersBin = !visible
        }
    }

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
                        let nextWidth = min(max(origin + value.translation.width, 250), 480)
                        EditorDragFrameCoalescer.shared.submit {
                            instantly { libraryResizeDraft = nextWidth }
                        }
                    }
                    .onEnded { _ in endSplitterDrag() }
            )
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                instantly {
                    libraryResizeDraft = nil
                    libraryPanelWidth = EditorPanelLayout.defaultLibraryWidth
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

    func editorInspectorColumn(width: CGFloat) -> some View {
        // Freeze the width passed into `EditorInspectorView` during active
        // splitter dragging so `.equatable()` skips diffing the 2,200-line
        // inspector tree on every drag pixel; the outer container clips smoothly
        // and commits the exact width once on release.
        let stableContentWidth = inspectorResizeDraft == nil ? width : EditorInspectorSizing.clampedContentWidth(CGFloat(inspectorWidth))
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
        .frame(width: width)
        .background(EditorTheme.panelSurface)
        .clipped()
    }

    private var canDeleteCurrentProject: Bool {
        context.projectIdentity.packageURL != nil && !isEditingTitle && !isCropping
            && !showsExportSheet && !context.exporter.preparation.exporting
            && !playbackController.voiceover.isActive
    }

    var projectMenu: some View {
        EditorActionMenu(title: "项目", items: [
            .action("打开项目…") { hostActions.openProject() },
            .action("打开导出文件夹") { AppPreferences.openFolderInFinder(AppPreferences.exportDirectoryURL) },
            .separator,
            .action("导出项目源文件…", isEnabled: context.media.source != nil) { hostActions.exportProjectSourceMedia() },
            .separator,
            .action("键盘快捷键", systemImage: "keyboard") { showsShortcutCheatsheet = true },
            .separator,
            .action("删除当前项目…", systemImage: "trash", isEnabled: canDeleteCurrentProject) { hostActions.deleteProject() }
        ]) {
            AppLineIcon(kind: .chevronDown, size: 10)
                .foregroundStyle(EditorTheme.secondaryText)
                .frame(width: 22, height: 28)
        }
        .disabled(isCropping)
        .accessibilityIdentifier("editor.project.menu")
    }

    /// The order of title, disclosure and pencil doesn't change while typing.
    func editorToolbar(layout: EditorWorkspaceLayout, width: CGFloat) -> some View {
        let compact = width < 1120
        let inspectorShown = !editorStore.monitorMode.hidesSides && panelLayout(width: width).hasInspector
        return ZStack {
            EditorWindowChromeInteraction().accessibilityHidden(true)
            HStack(spacing: 5) {
                EditorWindowButtons { editorWindow }
                DogMark(size: 21)
                HStack(spacing: 0) {
                    EditorViewScope { titleEditor(compact: compact) }
                    projectMenu
                    Button {
                        if isEditingTitle { commitTitleEdit() } else { beginTitleEditing() }
                    } label: {
                        AppLineIcon(kind: isEditingTitle ? .check : .pencil, size: 15)
                            .foregroundStyle(isEditingTitle ? EditorTheme.focus : EditorTheme.bodyText)
                            .frame(width: 28, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.editorToolbarPress)
                    .help(appLocalized(isEditingTitle ? "完成" : "重命名项目"))
                    .accessibilityLabel(appLocalized(isEditingTitle ? "完成" : "重命名项目"))
                    .accessibilityIdentifier("editor.project.pencil")
                }
                .background(EditorTextInputRegionAnchor(region: titleInputRegion))
                EditorPersistenceIndicator(hostActions: hostActions, editorStore: editorStore)
                Button { hostActions.revealProjectInFinder() } label: {
                    AppLineIcon(kind: .folder, size: 17)
                        .foregroundStyle(EditorTheme.bodyText)
                        .frame(width: 30, height: 30).contentShape(Rectangle())
                }
                .buttonStyle(.editorToolbarPress)
                .disabled(isEditingTitle || context.projectIdentity.packageURL == nil)
                .help(appLocalized("在访达中显示当前项目"))
                .accessibilityLabel(appLocalized("在访达中显示当前项目"))
                .accessibilityIdentifier("editor.project.reveal")
                Spacer(minLength: 4)
                if !inspectorShown {
                    Button(action: toggleInspector) {
                        EditorToolbarIconSurface(systemName: "sidebar.right", isActive: false)
                    }
                    .buttonStyle(.editorToolbarPress)
                    .help(appLocalized("显示检查器"))
                    .accessibilityLabel(appLocalized("显示检查器"))
                    .accessibilityIdentifier("editor.inspector.toggle")
                    .firstUseTourTarget("editor.inspector.button", in: .editor, highlight: .rounded(7))
                }
                stylePresetControl(compact: compact)
                EditorAppearanceToggleButton(iconSize: 16)
                Button(role: .destructive) { hostActions.deleteProject() } label: {
                    AppLineIcon(kind: .trash, size: 16)
                        .foregroundStyle(EditorTheme.bodyText)
                        .frame(width: 30, height: 30).contentShape(Rectangle())
                }
                .buttonStyle(.editorToolbarPress)
                .disabled(!canDeleteCurrentProject)
                .help(appLocalized("删除当前项目…"))
                .accessibilityLabel(appLocalized("删除当前项目…"))
                .accessibilityIdentifier("editor.project.delete")
                Button { AppSettingsWindowController.shared.show(relativeTo: editorWindow) } label: {
                    AppLineIcon(kind: .settings, size: 16)
                        .foregroundStyle(EditorTheme.bodyText)
                        .frame(width: 30, height: 30).contentShape(Rectangle())
                }
                .buttonStyle(EditorToolbarPressButtonStyle())
                .help("设置（⌘,）").accessibilityLabel("设置")
                .accessibilityIdentifier("editor.app-settings")
                EditorToolbarDivider()
                EditorExportPreferencesButton(context: context, store: editorStore, media: mediaSession,
                    playback: playbackController, session: exportPreferences,
                    suppressHint: isCropping || showsExportSheet || showsScenePresetPopover || isNamingStylePreset
                        || showsShortcutCheatsheet || pendingRecordingImport != nil || assetMonitor.previewing != nil
                        || isEditingTitle || pendingStylePreset != nil || stylePresetNotice != nil || hostActions.errorMessage != nil,
                    compact: compact)
                    .disabled(isCropping)
                    .zIndex(1)
                Button { presentExport(scope: .fullProject) } label: {
                    DeliveryActionLabel(exporter: context.exporter)
                }
                .buttonStyle(EditorPrimaryPillButtonStyle())
                .background(EditorPopoverCompanion.Marker(companion: exportPreferences.companion))
                .disabled(isCropping)
                .help(appLocalized(isCropping ? "请先完成或取消裁切" : "导出成片（⌘E）"))
                .firstUseTourTarget("editor.export", in: .editor, highlight: .rounded(8))
            }
            .padding(.trailing, 12)
        }
        .frame(height: EditorChromeMetrics.titleBarHeight)
        .background(EditorTheme.chromeBar)
    }

    private var framingTools: some View {
        HStack(spacing: 3) {
            programmeBarLeading
            Button {
                withAnimation(SpringMotion.fade) { showsCompositionGrid.toggle() }
            } label: {
                AppLineIcon(kind: .grid, size: 16)
                    .foregroundStyle(showsCompositionGrid ? EditorTheme.focus : EditorTheme.bodyText)
                    .frame(width: 29, height: 29)
                    .background(showsCompositionGrid ? EditorTheme.selectionWash : .clear,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.editorToolbarPress)
            .help(appLocalized("构图参考线，仅预览"))
            .accessibilityLabel(appLocalized("构图参考线"))
            .accessibilityAddTraits(showsCompositionGrid ? .isSelected : [])
            .accessibilityIdentifier("editor.monitor.grid")
        }
    }

    private func reviewTools(width: CGFloat) -> some View {
        HStack(spacing: 3) {
            EditorReviewTools(player: playbackController)
            EditorPreviewQualityToggle(compact: width < 480, mode: $previewResolutionMode)
            if width >= 452 { EditorToolbarDivider() }
            monitorSizeControls
        }
    }

    @ViewBuilder private var monitorFooter: some View {
        if isCropping || assetMonitor.isPreviewing || monitorFocused {
            constrainedFooter
        } else {
            ViewThatFits(in: .horizontal) {
                EditorProgrammeBarLayout {
                    transportTime(compact: false)
                    transportButtons
                    EditorListeningLevel(playback: playbackController, compact: false)
                    framingTools
                    reviewTools(width: .infinity)
                    Rectangle().fill(EditorTheme.hairline).accessibilityHidden(true)
                    Rectangle().fill(EditorTheme.hairline).accessibilityHidden(true)
                }
                .background { Color.clear.contentShape(Rectangle()).onTapGesture(perform: clearStageSelection) }
                constrainedFooter
            }
            .clipped()
        }
    }

    private var constrainedFooter: some View {
        EditorMonitorFooterLayout(focused: monitorFocused) {
            GeometryReader { area in
                canvasBar(
                    width: area.size.width,
                    stacked: EditorCanvasBarMetrics.stacked(width: area.size.width, focused: monitorFocused)
                )
                .frame(minWidth: 0, maxWidth: .infinity)
            }
        }
    }

    private func canvasBar(width: CGFloat, stacked: Bool) -> some View {
        let height = EditorCanvasBarMetrics.height
        return VStack(spacing: EditorCanvasBarMetrics.gap) {
            if isCropping {
                let session = editorStore.cropSession
                monitorStrip(width: width) {
                    EditorCropTransportControls(
                        store: editorStore, draft: cropDraftBinding, width: width, stacked: stacked,
                        onReset: resetCrop, onCancel: discardCrop, onConfirm: confirmCrop
                    ) {
                        transportTime(compact: width < (session.offersChoice ? 510 : 455),
                                      clipStart: session.start, clipDuration: session.duration)
                    }
                }
            } else if let previewing = assetMonitor.previewing {
                monitorStrip(width: width) {
                    EditorAssetPreviewControls(previewing: previewing, playback: assetMonitor.playback,
                                               playKey: editorStore.shortcuts[.play].label,
                                               width: width, stacked: stacked) {
                        assetMonitor.returnToProgramme()
                    }
                }
            } else {
                let controls = EditorMonitorBarLayout(width: width) {
                    transportTime(compact: width < 438)
                    transportButtons
                    HStack(spacing: 6) {
                        EditorListeningLevel(playback: playbackController, compact: width < 390)
                        if monitorFocused { leaveScreeningButton }
                    }
                }
                if stacked {
                    monitorStrip(width: width) { controls }
                        .frame(height: height)
                } else {
                    controls
                        .frame(minWidth: 0, maxWidth: .infinity)
                        .background { Color.clear.contentShape(Rectangle()).onTapGesture(perform: clearStageSelection) }
                        .clipped()
                }
                if stacked {
                    monitorStrip(width: width) {
                        HStack(spacing: 0) {
                            framingTools
                            Spacer(minLength: 4)
                            reviewTools(width: width)
                        }
                        .frame(minWidth: width, idealWidth: width)
                    }
                    .frame(height: EditorCanvasBarMetrics.tools)
                }
            }
        }
        .frame(height: EditorCanvasBarMetrics.controlsHeight(stacked: stacked))
        .transaction(value: isCropping) { $0.animation = nil }
    }

    private func monitorStrip<Content: View>(width: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        ScrollView(.horizontal) {
            content()
                .frame(minWidth: width)
                .background { Color.clear.contentShape(Rectangle()).onTapGesture(perform: clearStageSelection) }
        }
        .scrollIndicators(.never)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .frame(width: width)
    }

    var programmeBarLeading: some View {
        HStack(spacing: 2) {
            previewControls
            EditorActionMenu(title: "添加到画面", items: [
                .action("柔化或突出", systemImage: "camera.metering.spot") { addMosaicAtPlayhead() },
                .action("导入贴图…", systemImage: "photo.badge.plus") { addStickerAtPlayhead() },
                .action("粘贴图片", systemImage: "doc.on.clipboard", isEnabled: canPasteOverlayImage) { addPastedSticker() }
            ]) {
                EditorMonitorBarButtonSurface(accessibilityTitle: "添加到画面", iconOnly: true) {
                    AppLineIcon(kind: .plus, size: 16)
                }
            }
            .disabled(transportDuration <= 0)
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
                    AppLineIcon(kind: .previousFrame, size: 13.2)
                }
            }
            .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 8, showsHover: false))
            .help(String(format: appLocalized("上一帧（%@） · 后退 5 帧（%@）"),
                         editorStore.shortcuts[.previousFrame].label, editorStore.shortcuts[.backFive].label))
            .accessibilityLabel("上一帧")
            // The one solid control: an ink disc, the glyph in the panel tone.
            Button {
                playbackController.togglePlaybackFromUserIntent(for: editorStore.project.timeline.sourceSequence)
            } label: {
                AppLineIcon(kind: playbackController.isPlaying ? .pause : .play, size: 18)
                    .foregroundStyle(EditorTheme.panelSurface)
                    .frame(width: 36, height: 36)
                    .background(EditorTheme.primaryText, in: Circle())
            }
            .buttonStyle(EditorMonitorPlayButtonStyle())
            .onHover { inside in if inside { playbackController.anticipatePlayback() } }
            .disabled(!playbackController.acceptsPlaybackIntent)
            .help(String(format: appLocalized(playbackController.isPlaying ? "暂停（%@）" : "播放（%@）"), editorStore.shortcuts[.play].label))
            .accessibilityLabel(appLocalized(playbackController.isPlaying ? "暂停" : "播放"))
            Button { stepTransport(byFrames: 1) } label: {
                EditorMonitorBarButtonSurface(accessibilityTitle: "下一帧", iconOnly: true) {
                    AppLineIcon(kind: .nextFrame, size: 13.2)
                }
            }
            .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 8, showsHover: false))
            .help(String(format: appLocalized("下一帧（%@） · 前进 5 帧（%@）"),
                         editorStore.shortcuts[.nextFrame].label, editorStore.shortcuts[.forwardFive].label))
            .accessibilityLabel("下一帧")
        }
    }

    var transportDuration: TimeInterval {
        mediaSession.displayDuration(for: editorStore.project.timeline.sourceSequence)
    }

    func transportTime(compact: Bool, clipStart: TimeInterval = 0, clipDuration: TimeInterval? = nil) -> some View {
        let total = clipDuration ?? transportDuration
        let duration = Self.transportTimestamp(total)
        return HStack(spacing: 4) {
            // Reserve enough digits for the whole programme without laying out the bar on each tick.
            Text(duration)
                .hidden()
                .fixedSize()
                .frame(minWidth: 70, minHeight: 20)
                .overlay { NativePlaybackTimeView(playbackController: playbackController, duration: total, start: clipStart) }
            if !compact {
                Text("/ " + duration)
                    .foregroundStyle(EditorTheme.secondaryText)
                    .fixedSize()
            }
        }
        .font(.system(size: 14, weight: .medium, design: .monospaced))
    }

    static func transportTimestamp(_ time: TimeInterval) -> String {
        let centiseconds = max(Int((max(time, 0) * 100).rounded(.down)), 0)
        return String(format: "%02d:%02d.%02d", centiseconds / 6_000, (centiseconds / 100) % 60, centiseconds % 100)
    }

    private func beginTitleEditing() {
        guard !isEditingTitle else { return }
        titleDraft = context.projectIdentity.titleDraft(for: editorStore.project.title)
        isEditingTitle = true
        titleFieldFocused = true
    }

    @ViewBuilder
    private func titleEditor(compact: Bool) -> some View {
        let limit: CGFloat = compact ? 145 : 240
        if isEditingTitle {
            TextField(appLocalized("项目名称"), text: $titleDraft)
                .textFieldStyle(.plain).font(.appUI(size: 13, weight: .semibold))
                .tint(EditorTheme.focus)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .frame(width: EditorTitleMetrics.inputWidth(original: projectDisplayTitle, draft: titleDraft, limit: limit),
                       height: 28)
                .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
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
            Button(action: beginTitleEditing) {
                Text(projectDisplayTitle)
                    .font(.appUI(size: 13, weight: .semibold))
                    .foregroundStyle(EditorTheme.primaryText)
                    .lineLimit(1).truncationMode(.middle)
                    .padding(.horizontal, 8).frame(height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: EditorInterfaceRadius.control))
            .frame(maxWidth: limit, alignment: .leading)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel("重命名项目").accessibilityValue(projectDisplayTitle)
            .help("点击重命名项目")
        }
    }

    var projectDisplayTitle: String {
        context.projectIdentity.displayTitle(for: editorStore.project.title)
    }

    var previewControls: some View {
        HStack(spacing: 4) {
            EditorCanvasRatioSelector(canvas: Binding(
                get: { editorStore.project.canvas },
                set: { value in
                    guard cropPresentation.permits(.changeCanvasAspectRatio) else { return }
                    performEditorCommand {
                        try editorStore.changeProgrammeAspect(value.aspectRatio, custom: value.customAspectRatio)
                    }
                }))
                .accessibilityIdentifier("editor.canvas.aspect-ratio")

            Button { beginCrop() } label: {
                EditorMonitorBarButtonSurface(accessibilityTitle: "裁切", iconOnly: true) {
                    AppLineIcon(kind: .crop, size: 17)
                }
            }
            .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 8, showsHover: false))
            .accessibilityIdentifier("editor.crop.begin")
            .help(appLocalized("拖动边角裁剪录制画面，按 Esc 取消"))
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
                isSplitterResizing: isResizingMonitor,
                showsEditingControls: !monitorFocused,
                cropDraft: cropDraftBinding,
                wallpaperURLResolver: context.wallpaperURL,
                projectAssetURLResolver: context.projectAssetURL,
                assetRootURL: hostActions.projectPackageURL(),
                onCanvasFocused: { previewCanvasFocused = true },
                onBackgroundSelected: {
                    if editorStore.cameraSyncSelection != nil { playbackController.cancelCameraSyncAudition() }
                    editorStore.claimTimelineKeyboardFocus()
                    editorStore.groupSelection.removeAll()
                    inspectorRoute.openMonitorBackground()
                    if !currentPanels.hasInspector { toggleInspector() }
                },
                onKeyboardSelected: {
                    // A second click can come from another settings page even
                    // when the timeline selection itself hasn't changed.
                    inspectorRoute.followSelection(from: nil, to: editorStore.selection, in: editorStore.previewProject)
                    if !currentPanels.hasInspector { toggleInspector() }
                },
                onError: hostActions.reportError
            )
            .focusable(true)
            .focused($previewCanvasFocused)
            .focusEffectDisabled()
            .onPasteCommand(of: [.image, .fileURL]) { _ in
                addPastedSticker()
            }

            EditorPreviewReadiness(mediaSession: mediaSession, playbackController: playbackController)
                .equatable()
                .padding(14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
        let history: ObjectIdentifier
        let resizing: Bool
    }

    func timeline(panelHeight: CGFloat, layout: EditorWorkspaceLayout) -> some View {
        let inputs = TimelineInputs(
            session: context.id, store: ObjectIdentifier(editorStore), media: ObjectIdentifier(mediaSession),
            playback: ObjectIdentifier(playbackController), cameraSync: isCameraSyncEditing && selectedInspector == .camera,
            deactivation: windowDeactivationRevision, height: panelHeight, layout: layout,
            tracks: timelineTrackVisibility, history: ObjectIdentifier(history), resizing: isResizingMonitor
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
                history: history,
                onError: hostActions.reportError,
                isLayoutTransitioning: inputs.resizing,
                onPreferredHeightChange: updatePreferredTimelineHeight
            )
        }
        .equatable()
        .disabled(isCropping || monitorFocused)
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

/// Keep the controls independent of per-frame playhead observation.
private struct EditorReviewTools: View {
    let player: EditorPlaybackController

    var body: some View {
        let speed = player.reviewSpeed
        let repeats = player.repeatsPreview
        HStack(spacing: 1) {
            EditorActionMenu(title: "预览倍速，不影响成片", items:
                EditorPlaybackController.ReviewSpeed.allCases.map { choice in
                    .action(choice.label, isOn: choice == speed) { player.setReviewSpeed(choice) }
                }, arrowEdge: .top
            ) {
                Text(speed.label)
                    .font(.appUI(size: 12.5, weight: .semibold))
                    .monospacedDigit().contentTransition(.numericText())
                    .foregroundStyle(speed == .normal ? EditorTheme.bodyText : EditorTheme.focus)
                    .frame(minWidth: 39, minHeight: 29).contentShape(Rectangle())
                    .animation(SpringMotion.fade, value: speed)
            }
            .accessibilityValue(speed.label)
            .accessibilityIdentifier("editor.monitor.speed")
            Button { player.repeatsPreview.toggle() } label: {
                AppLineIcon(kind: .repeatPlayback, size: 16)
                    .foregroundStyle(repeats ? EditorTheme.focus : EditorTheme.bodyText)
                    .frame(width: 29, height: 29)
                    .background(repeats ? EditorTheme.selectionWash : .clear,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .contentShape(Rectangle())
                    .animation(SpringMotion.fade, value: repeats)
            }
            .buttonStyle(.editorToolbarPress)
            .help(appLocalized("循环播放"))
            .accessibilityLabel(appLocalized("循环播放"))
            .accessibilityAddTraits(repeats ? .isSelected : [])
            .accessibilityIdentifier("editor.monitor.repeat")
            Rectangle().fill(EditorTheme.hairline).frame(width: 1, height: 15).padding(.horizontal, 6)
        }
    }
}

/// During title-bar zoom only this outer fit changes. The renderer, grid,
/// crop handles and other overlays keep a single source aspect and centre.
private struct EditorMonitorFit: ViewModifier {
    let width: CGFloat
    let height: CGFloat

    func body(content: Content) -> some View {
        GeometryReader { area in
            let scale = min(area.size.width / max(width, 1), area.size.height / max(height, 1))
            content
                .scaleEffect(scale)
                .position(x: area.size.width / 2, y: area.size.height / 2)
        }
    }
}
