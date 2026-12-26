import AppKit
import AVFoundation
import RecorderCore
import SwiftUI
import UniformTypeIdentifiers

extension EditorView {
    func cancelTitleEdit() {
        guard isEditingTitle else { return }
        // End editing before releasing focus so the blur callback cannot save
        // the discarded draft or create a rename transaction.
        isEditingTitle = false
        titleDraft = context.projectIdentity.titleDraft(for: editorStore.project.title)
        titleFieldFocused = false
    }

    func handleEditorDisappear() {
        EditorLibraryPanel.remember(editorStore.libraryPage)
        recordingImportTask?.cancel()
        editorStore.recordingImportGeneration &+= 1
        editorStore.requestRecordingImports = { _, _ in }
        editorStore.recordingDurations = { [:] }
        editorStore.insertRecordingSourceHook = { _, _, _ in }
        editorStore.cropRecording = { _ in }
        editorStore.revealRecording = { _ in }
        editorStore.placeMedia = { _ in }
        editorStore.playheadTime = { 0 }
        editorStore.seekPlayhead = { _ in }
        editorStore.reportError = nil
        editorStore.outputDuration = { 0 }
        AgentBridgeServer.shared.detach(store: editorStore)
        stylePresetTask?.cancel()
        resolveExternalAction(.windowClosing)
        context.playhead?.remember(playbackController.latestOutputTime, duration: playbackController.duration)
        playbackController.invalidate()
        mediaSession.invalidate()
        HTMLMotionRenderer.shared.close()
        editorStore.detachUndoManager()
        removeSpaceKeyMonitor()
        removeTitleEditingMouseMonitor()
        EditorMenuBridge.shared.detachEditor(undoManager: undoManager)
    }

    func commitTitleEdit() {
        guard isEditingTitle else { return }
        let trimmed = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        isEditingTitle = false
        titleFieldFocused = false
        guard !trimmed.isEmpty, trimmed != editorStore.project.title else { return }
        var renamed = editorStore.project
        renamed.title = trimmed
        do {
            try editorStore.replaceProject(with: renamed, actionName: "重命名项目")
            _ = hostActions.renameProject(to: trimmed)
        } catch {
            hostActions.reportError(error.localizedDescription)
        }
    }

    private func focusPlacedOverlay() {
        if let selection = editorStore.selection { editorStore.trackReveal.send(selection) }
        editorStore.claimTimelineKeyboardFocus()
        previewCanvasFocused = true
    }

    func addMosaicAtPlayhead() {
        let insertionTime = overlayInsertionTime
        playbackController.seek(to: insertionTime, pausing: true)
        do {
            _ = try editorStore.addMosaic(
                at: insertionTime,
                outputDuration: mediaSession.outputDuration
            )
            focusPlacedOverlay()
        } catch {
            hostActions.reportError(error.localizedDescription)
        }
    }

    func addStickerAtPlayhead() {
        Task { @MainActor in
            guard let relativePath = await hostActions.importOverlayImage() else { return }
            addSticker(relativePath: relativePath)
        }
    }

    /// The one way a bin file reaches the timeline: it lands where the
    /// placement says — the playhead, a drop point on a layer, or the main
    /// track — and brings only the span its in and out marks enclose.
    func place(_ placement: EditorMediaPlacement) {
        let asset = placement.asset
        guard ProjectFiles.exists(asset.path) else {
            hostActions.reportError(appLocalized("素材文件找不到了，请在素材箱里重新关联。"))
            return
        }
        let insertionTime = placement.time ?? overlayInsertionTime
        let range = placement.sourceRange
        if asset.kind == .audio {
            MediaAudition.shared.stop()
            EditorAssetMonitor.shared.playback.pause()
        }
        // Only a file that can carry the programme joins the main track;
        // anything else dropped there goes on a layer of its own.
        if placement.lane == .mainTrack {
            guard asset.kind == .video || asset.kind == .image
                || (asset.kind == .animation && HTMLMotion.isHTMLMotion(asset.path)) else {
                place(EditorMediaPlacement(asset: asset, time: insertionTime, lane: .newLayer, sourceRange: range))
                return
            }
            playbackController.pause()
            let sources = mediaSession.sourceDurations
            Task { @MainActor in
                do {
                    try await editorStore.insertOnMainTrack(asset, at: insertionTime,
                                                            sourceDurations: sources, sourceRange: range)
                } catch {
                    hostActions.reportError(error.localizedDescription)
                }
            }
            return
        }
        playbackController.seek(to: insertionTime, pausing: true)
        let lane = placement.lane
        if asset.kind == .video {
            let path = asset.path, duration = mediaSession.outputDuration
            Task { @MainActor in
                do {
                    _ = try await editorStore.addVideoClip(
                        sourcePath: path, at: insertionTime,
                        outputDuration: duration, sourceRange: range
                    ) { clip in
                        if case let .layer(n) = lane { clip.layerIndex = n }
                    }
                    focusPlacedOverlay()
                } catch {
                    hostActions.reportError(error.localizedDescription)
                }
            }
            return
        }
        // Placing and moving onto the dropped-on track is one undo step.
        func settle() {
            guard lane != .newLayer, asset.kind != .audio else { return }
            commitTimelineEdit(editorStore, action: "放置素材") { editorStore.assign(editorStore.selection, to: lane, in: &$0) }
        }
        editorStore.beginUndoBatch()
        defer { settle(); editorStore.endUndoBatch(actionName: appLocalized("放置素材")) }
        do {
            switch asset.kind {
            case .animation:
                _ = try editorStore.addAnimation(
                    sourcePath: asset.path, at: insertionTime,
                    outputDuration: mediaSession.outputDuration, sourceRange: range)
            case .audio:
                let row: Int? = if case let .audio(n) = lane { n } else { nil }
                _ = try editorStore.addAudioClip(
                    sourcePath: asset.path, kind: .forAsset(at: asset.path), at: insertionTime,
                    outputDuration: mediaSession.outputDuration, sourceRange: range, lane: row)
            case .image:
                guard let relativePath = hostActions.importOverlayImage(from: ProjectFiles.url(asset.path)) else { return }
                try commitSticker(relativePath: relativePath, insertionTime: insertionTime)
            case .video:
                break
            }
            focusPlacedOverlay()
        } catch {
            hostActions.reportError(error.localizedDescription)
        }
    }

    func addPastedSticker() {
        guard !isCropping,
              mediaSession.outputDuration > 0,
              let relativePath = hostActions.pasteOverlayImage() else { return }
        addSticker(relativePath: relativePath, assetName: appLocalized("粘贴的图片"))
    }

    func addSticker(
        relativePath: String,
        assetName: String? = nil,
        insertionTime: TimeInterval? = nil
    ) {
        do {
            try commitSticker(
                relativePath: relativePath,
                assetName: assetName,
                insertionTime: insertionTime
            )
        } catch {
            hostActions.reportError(error.localizedDescription)
        }
    }

    func commitSticker(
        relativePath: String,
        assetName: String? = nil,
        insertionTime: TimeInterval? = nil
    ) throws {
        let insertionTime = insertionTime ?? overlayInsertionTime
        playbackController.seek(to: insertionTime, pausing: true)
        _ = try editorStore.addSticker(
            relativePath: relativePath,
            assetName: assetName,
            at: insertionTime,
            outputDuration: mediaSession.outputDuration
        )
        focusPlacedOverlay()
    }

    var overlayInsertionTime: TimeInterval {
        let duration = max(mediaSession.outputDuration, 0)
        let minimumVisibleDuration = min(0.25, duration)
        return min(
            max(playbackController.outputTime, 0),
            max(duration - minimumVisibleDuration, 0)
        )
    }

    private static var cachedPasteImageState: (changeCount: Int, canPaste: Bool) = (-1, false)

    var canPasteOverlayImage: Bool {
        let pasteboard = NSPasteboard.general
        let changeCount = pasteboard.changeCount
        if Self.cachedPasteImageState.changeCount == changeCount {
            return Self.cachedPasteImageState.canPaste
        }
        let result: Bool
        if pasteboard.canReadItem(
            withDataConformingToTypes: [UTType.image.identifier]
        ) {
            result = true
        } else if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: nil
        ) as? [URL] {
            result = urls.contains { url in
                guard let type = UTType(filenameExtension: url.pathExtension) else {
                    return false
                }
                return type.conforms(to: .image)
            }
        } else {
            result = false
        }
        Self.cachedPasteImageState = (changeCount, result)
        return result
    }

    func performWorkspaceReflow(_ changes: () -> Void) {
        workspaceReflowTask?.cancel()
        reflowGeneration &+= 1
        let generation = reflowGeneration
        isWorkspaceReflowing = true
        withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : SpringMotion.standard, completionCriteria: .logicallyComplete, changes) {
            if reflowGeneration == generation { isWorkspaceReflowing = false }
        }
    }

    func installSpaceKeyMonitor() {
        guard spaceKeyMonitor == nil else { return }
        spaceKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.window?.identifier?.rawValue
                    == "cn.laogou.dogsc.editor-window", NSApp.modalWindow == nil,
                  !event.targetsPresentedContent, !FirstUseTourController.ownsNavigation(event) else { return event }
            if playbackController.voiceover.isActive,
               event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
               event.keyCode == 49 || event.keyCode == 53,
               (event.window?.firstResponder as? NSTextView)?.isEditable != true {
                if !event.isARepeat {
                    let session = playbackController.voiceover
                    session.finish(keep: event.keyCode == 49 && session.phase == .recording)
                }
                return nil
            }
            if !event.isARepeat { playbackController.noteEditorInput() }
            if handleMonitorKey(event) { return nil }
            if event.keyCode == 53, isCropping {
                if !event.isARepeat, !editorStore.cropSession.cancelStroke(in: editorStore) {
                    discardCrop()
                }
                return nil
            }
            if isCropping, editorStore.cropSession.stroke != nil,
               [36, 49, 76, 123, 124, 125, 126].contains(event.keyCode) { return nil }
            if event.keyCode == 36 || event.keyCode == 76, isCropping, !event.isARepeat,
               !((NSApplication.shared.keyWindow?.firstResponder as? NSTextView)?.isEditable ?? false) {
                confirmCrop()
                return nil
            }
            let exportModifiers = event.modifierFlags.intersection([
                .command, .control, .option,
            ])
            if isCropping, exportModifiers.isEmpty, (123...126).contains(event.keyCode),
               (event.window?.firstResponder as? NSTextView)?.isEditable != true {
                editorStore.cropSession.nudge(event.keyCode, large: event.modifierFlags.contains(.shift), in: editorStore)
                return nil
            }
            if event.keyCode == 7, // X
               exportModifiers == [.option],
               !event.isARepeat {
                guard event.window?.identifier?.rawValue
                        == "cn.laogou.dogsc.editor-window" else { return event }
                if let textView = NSApplication.shared.keyWindow?.firstResponder as? NSTextView,
                   textView.isEditable {
                    return event
                }
                presentSelectedPrimaryRangeExport()
                return nil
            }
            guard event.keyCode == 49, !event.isARepeat else { return event }
            if let textView = NSApplication.shared.keyWindow?.firstResponder as? NSTextView,
               textView.isEditable {
                return event
            }
            if isCropping {
                guard exportModifiers.isEmpty else { return event }
                editorStore.cropSession.togglePreview()
                return nil
            }
            // Previewing a bin file borrows the monitor, and with it Space:
            // the key must drive the picture the viewer is looking at.
            if EditorAssetMonitor.shared.isPreviewing {
                NSApplication.shared.keyWindow?.makeFirstResponder(nil)
                EditorAssetMonitor.shared.playback.toggle()
                return nil
            }
            // EDT-015: transport owns Space whenever the user is not typing.
            // A focused AppKit button/slider must not remain the first
            // responder and replay its own action on the next key press.
            NSApplication.shared.keyWindow?.makeFirstResponder(nil)
            // Release timeline-only selections/auditions before transport.
            // Posting synchronously ensures the normal playback request wins
            // over any pending camera-sync audition.
            NotificationCenter.default.post(
                name: .editorWillTogglePlaybackFromSpace,
                object: playbackController
            )
            // Media can be rebuilding after a sync-point edit. Do not discard
            // Space in that interval: queue the user's play request and start
            // as soon as the new generation is ready.
            playbackController.togglePlaybackFromUserIntent(for: editorStore.project.timeline.sourceSequence)
            return nil
        }
    }

    func presentExport(scope: EditorExportScope) {
        guard !isCropping, !showsExportSheet else { return }
        exportScope = scope
        hostActions.clearError()
        _ = editorStore.prepareForExternalAction(.export)
        guard exportPreferences.apply(to: editorStore) else { return }
        showsExportSheet = true
    }

    func presentSelectedPrimaryRangeExport() {
        guard !isCropping, !showsExportSheet else { return }
        let durations = mediaSession.sourceDurations
        let map = try? EditorPrimaryTimelinePresentation.timelineMap(
            sourceDurations: durations,
            project: editorStore.project
        )
        guard let map else {
            hostActions.reportError("时间线尚未准备完成，暂时无法导出选区。")
            return
        }
        do {
            presentExport(scope: try .selection(editorStore.selectedPrimarySegmentIDs, in: map))
        } catch {
            hostActions.reportError(error.localizedDescription)
        }
    }

    func synchronizePrimarySegmentSelection(with selection: EditorSelection?) {
        guard case let .primarySegment(id) = selection else {
            // ⇧/⌘-adding a clip keeps the primary segments already selected.
            let modifiers = NSEvent.modifierFlags
            if selection != nil, modifiers.contains(.shift) || modifiers.contains(.command) { return }
            editorStore.selectedPrimarySegmentIDs.removeAll()
            return
        }
        guard !editorStore.selectedPrimarySegmentIDs.contains(id) else { return }
        editorStore.selectedPrimarySegmentIDs = [id]
    }

    func removeSpaceKeyMonitor() {
        if let spaceKeyMonitor {
            NSEvent.removeMonitor(spaceKeyMonitor)
            self.spaceKeyMonitor = nil
        }
    }

    /// SwiftUI's title TextField lives in the full-size custom title bar. In
    /// that hierarchy, clicking the canvas or timeline does not consistently
    /// resign the field editor. Observe editor mouse-downs and end title
    /// editing only when the click is outside any text input; the original
    /// event is still delivered to the clicked control.
    func installTitleEditingMouseMonitor() {
        guard titleEditingMouseMonitor == nil else { return }
        titleEditingMouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { event in
            guard event.window?.identifier?.rawValue
                    == "cn.laogou.dogsc.editor-window",
                  !event.targetsPresentedContent else { return event }
            playbackController.noteEditorInput()
            // AppKit will hit-test the click. A second walk of the entire
            // hosting hierarchy is only needed to decide whether to end editing.
            guard isEditingTitle || (event.window?.firstResponder as? NSTextView)?.isEditable == true else {
                return event
            }
            let targetsTextInput = (isEditingTitle && titleInputRegion.contains(event))
                || mouseEventTargetsTextInput(event)

            // NSTextView keeps its caret even after the user resumes working
            // on empty inspector/timeline chrome. End any editable field when
            // the click is genuinely outside another text input, restoring
            // S/Q/W/Space to the global editor shortcut router immediately.
            if !targetsTextInput,
               let textView = event.window?.firstResponder as? NSTextView,
               textView.isEditable {
                event.window?.makeFirstResponder(nil)
            }

            guard isEditingTitle, !targetsTextInput else { return event }
            DispatchQueue.main.async {
                if isEditingTitle { commitTitleEdit() }
            }
            return event
        }
    }

    func removeTitleEditingMouseMonitor() {
        if let titleEditingMouseMonitor {
            NSEvent.removeMonitor(titleEditingMouseMonitor)
            self.titleEditingMouseMonitor = nil
        }
    }

    func mouseEventTargetsTextInput(_ event: NSEvent) -> Bool {
        guard let window = event.window else { return false }
        return EditorTextInputHitTesting.targetsTextInput(at: event.locationInWindow, in: window)
    }

    func editorInspector(contentWidth: CGFloat, contentHeight: CGFloat) -> some View {
        @Bindable var route = inspectorRoute
        let inspector = EditorInspectorView(
            editorStore: editorStore,
            mediaSession: mediaSession,
            playbackController: playbackController,
            selectedInspector: selectedInspectorBinding,
            isCameraSyncEditing: $isCameraSyncEditing,
            settingsPage: $route.page,
            showsClipCanvas: $route.showsClipCanvas,
            visibleTimelineTracks: timelineTrackVisibilityBinding,
            isCropping: cropPresentation.inspectorMode == .cropInspector,
            cropDraft: cropDraftBinding,
            onMovement: { performShelfCommand(.movement($0)) },
            contentWidth: contentWidth,
            contentHeight: contentHeight,
            canCollapse: !isCropping,
            onChooseWallpaper: hostActions.chooseWallpaper,
            onError: hostActions.reportError
        )
        return inspector.equatable()
            .overlay(alignment: .topTrailing) {
                if !isCropping {
                    Button(action: toggleInspector) {
                        AppLineIcon(kind: .sidebarRight, size: 16)
                            .foregroundStyle(EditorTheme.bodyText)
                            .frame(width: 28, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.editorToolbarPress)
                    .accessibilityLabel(appLocalized("收起检查器"))
                    .accessibilityIdentifier("editor.inspector.collapse")
                    .help(appLocalized("收起检查器"))
                    .padding(.top, 11).padding(.trailing, 11)
                }
            }
    }
}
