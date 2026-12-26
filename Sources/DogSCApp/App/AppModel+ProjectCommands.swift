import AppKit
import AVFoundation
import Combine
import CoreGraphics
import Foundation
import OSLog
import RecorderCore
import UniformTypeIdentifiers

private let projectOpenLogger = Logger(
    subsystem: "cn.laogou.dogsc",
    category: "project-open"
)

extension AppModel {
    func applyRecordingSurfaceDefaults() {
        guard purpose == .recording else { return }
        let defaults = RecordingDefaults()
        captureSetup.setSurfaceVisibility(hidesDesktopFiles: defaults.hidesDesktopFiles, hidesDock: defaults.hidesDock)
    }

    func updateSurfaceVisibility(
        hidesDesktopFiles: Bool? = nil,
        hidesDock: Bool? = nil
    ) {
        // The preparation popover edits the next recording's configuration.
        // Persist it even when no stream exists; only the live filter update
        // below depends on an active display/area recording.
        if phase == .setup {
            let defaults = UserDefaults.standard
            if let hidesDesktopFiles { defaults.set(hidesDesktopFiles, forKey: AppPreferences.recordingHidesDesktopIconsKey) }
            if let hidesDock { defaults.set(hidesDock, forKey: AppPreferences.recordingHidesDockKey) }
        }
        let previous = configuration
        captureSetup.setSurfaceVisibility(
            hidesDesktopFiles: hidesDesktopFiles,
            hidesDock: hidesDock
        )
        guard phase == .recording,
              let run = recordingRuns.active,
              run.plan.configuration.source != .window,
              run.plan.configuration.source.capturesDesktop else { return }
        var updated = run.plan.configuration
        updated.hidesDesktopFiles = configuration.hidesDesktopFiles
        updated.hidesDock = configuration.hidesDock
        surfaceVisibilityTask?.cancel()
        surfaceVisibilityTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.recorder.updateSurfaceVisibility(
                    runID: run.id, configuration: updated
                )
                guard self.recordingRuns.isCurrent(run.id) else { return }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.recordingRuns.isCurrent(run.id) else { return }
                self.captureSetup.replaceConfiguration(previous)
                self.errorMessage = String(format: appLocalized("无法更新录制画面：%@"), appErrorDescription(error))
            }
        }
    }

    func restartCurrentRecording() {
        abandonCurrentRecording(restart: true)
    }

    func discardCurrentRecording() {
        abandonCurrentRecording(restart: false)
    }

    func elapsedRecordingTime(at date: Date) -> TimeInterval {
        guard let startedAt else { return 0 }
        let effectiveEnd = pauseStartedAt ?? date
        return max(effectiveEnd.timeIntervalSince(startedAt) - accumulatedPausedDuration, 0)
    }

    /// Choosing Edit is the only completion-card action that creates the
    /// editor. Media and the project already crossed the stop/save boundary.
    func editCompletedRecording(at position: TimeInterval = 0, duration: TimeInterval = 0) {
        guard phase == .recordingComplete,
              !isResolvingCompletedRecording,
              !AppDialogPresenter.isPresenting,
              currentSession != nil, recordingURL != nil else { return }
        if WindowCoordinator.hasRecordingProjectEditor {
            let sessionURL = currentSession?.packageURL
            isResolvingCompletedRecording = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { isResolvingCompletedRecording = false }
                guard await WindowCoordinator.closeRecordingProjectEditorForReplacement(),
                      phase == .recordingComplete,
                      currentSession?.packageURL == sessionURL else { return }
                openTake(at: position, duration: duration)
            }
            return
        }
        openTake(at: position, duration: duration)
    }

    private func openTake(at position: TimeInterval, duration: TimeInterval) {
        // Review plays the original recording. Transfer its timestamp only
        // when it is also an editor time, after any replacement has succeeded.
        if let package = currentSession?.packageURL, case .fullRecording = project.timeline.sourceSequence {
            playheadHistory.entry(for: package, createdAt: project.createdAt).remember(position, duration: duration)
        }
        recorderTransitionStage = .openingEditor
        phase = .editor
    }

    @discardableResult
    func saveCompletedRecording() async -> Bool {
        await persistCompletedRecording(resumingLiveInputs: true)
    }

    /// Escape and the window-close command keep the take: closing the
    /// completion card is saving it. Deleting is its own, undoable action.
    func requestCloseCompletedRecording(relativeTo owner: NSWindow? = nil) async {
        _ = await saveCompletedRecording()
    }

    /// Quitting with a take still on the completion card keeps it.
    func confirmCompletedRecordingForTermination(relativeTo owner: NSWindow? = nil) async -> Bool {
        guard phase == .recordingComplete else { return true }
        return await persistCompletedRecording(resumingLiveInputs: false)
    }

    func requestCloseProject(returningTo override: EditorLanding? = nil) {
        if phase == .recordingComplete {
            Task { @MainActor [weak self] in
                await self?.requestCloseCompletedRecording()
            }
            return
        }
        guard phase == .editor else { return }
        let landing = override ?? editorLanding
        guard currentSession != nil else {
            closeProject(returningTo: landing)
            return
        }
        if offersDiscardForUntouchedRecording,
           !currentRecordingHasEditorChanges {
            let sessionURL = currentSession?.packageURL
            AppDialogPresenter.present(AppDialog(
                title: "保留这次录制吗？",
                message: "录制已安全保存，还没有进行编辑。保留项目，或将这次录制移到废纸篓。",
                symbol: "record.circle", itemTitle: project.title,
                layout: .projectDecision,
                actions: [
                    .init(id: "cancel", title: "取消", role: .cancel),
                    .init(id: "delete", title: "移到废纸篓", role: .destructive),
                    .init(id: "keep", title: "保留项目", role: .primary)
                ]
            )) { [weak self] response in
                guard let self, self.phase == .editor,
                      self.currentSession?.packageURL == sessionURL else { return }
                switch response.actionID {
                case "keep": self.closePersistedProjectWithoutLocationPrompt(returningTo: landing)
                case "delete": self.deleteCurrentProjectAndClose(returningTo: landing)
                default: break
                }
            }
            return
        }

        if isCurrentProjectSaved {
            flushCurrentProjectAndClose(returningTo: landing)
            return
        }

        // A normal edited recording should already have been archived before
        // the editor opened. If that move failed (for example an unavailable
        // external folder), retry the configured destination rather than
        // making the user choose a location during close.
        if offersDiscardForUntouchedRecording,
           let session = currentSession,
           let destination = try? ProjectStore.automaticSaveDestination(
                for: project,
                session: session
           ) {
            saveCurrentProjectAndClose(to: destination, returningTo: landing)
            return
        }

        let sessionURL = currentSession?.packageURL
        AppDialogPresenter.present(AppDialog(
            title: "关闭项目前要保存吗？",
            message: "保存为项目，方便继续编辑；也可以将这次录制移到废纸篓。",
            symbol: "folder", itemTitle: project.title,
            layout: .projectDecision,
            actions: [
                .init(id: "cancel", title: "取消", role: .cancel),
                .init(id: "delete", title: "移到废纸篓", role: .destructive),
                .init(id: "save", title: "保存项目…", role: .primary)
            ]
        )) { [weak self] response in
            guard let self, self.phase == .editor,
                  self.currentSession?.packageURL == sessionURL else { return }
            switch response.actionID {
            case "save":
                Task { @MainActor [weak self] in
                    guard let self, let destination = await self.chooseProjectSaveDestination(),
                          self.phase == .editor, self.currentSession?.packageURL == sessionURL else { return }
                    self.saveCurrentProjectAndClose(to: destination, returningTo: landing)
                }
            case "delete": self.deleteCurrentProjectAndClose(returningTo: landing)
            default: break
            }
        }
    }

    func requestDeleteCurrentProject() {
        guard phase == .editor, let sessionURL = currentSession?.packageURL else { return }
        AppDialogPresenter.present(AppDialog(
            title: "删除这个项目？",
            message: "项目和其中的录制素材将移到废纸篓，需要时可从废纸篓恢复。",
            symbol: "trash", itemTitle: project.title,
            actions: [
                .init(id: "cancel", title: "取消", role: .cancel),
                .init(id: "delete", title: "移到废纸篓", role: .destructive)
            ]
        )) { [weak self] response in
            guard let self, response.actionID == "delete", self.phase == .editor,
                  self.currentSession?.packageURL == sessionURL else { return }
            self.deleteCurrentProjectAndClose(returningTo: self.editorLanding)
        }
    }

    private func closePersistedProjectWithoutLocationPrompt(returningTo landing: EditorLanding) {
        if isCurrentProjectSaved {
            flushCurrentProjectAndClose(returningTo: landing)
            return
        }
        guard let session = currentSession,
              let destination = try? ProjectStore.automaticSaveDestination(
                for: project,
                session: session
              ) else {
            errorMessage = "无法解析默认项目保存位置。"
            return
        }
        saveCurrentProjectAndClose(to: destination, returningTo: landing)
    }

    /// Title submission flushes the updated project and renames the package in
    /// one ProjectRepository.flushAndMove actor turn so autosave cannot race
    /// against moving the bundle on disk.
    func renameCurrentProjectPackage(to newTitle: String) {
        guard phase == .editor, let currentURL = currentSession?.packageURL else { return }
        let expectedSessionID = editorSessionID
        let snapshot = project
        let destination = ProjectStore.renamePackageDestination(at: currentURL, toTitle: newTitle)
        Task { @MainActor [weak self] in
            guard let self, self.editorSessionID == expectedSessionID else { return }
            do {
                if destination.standardizedFileURL.path == currentURL.standardizedFileURL.path {
                    _ = try await workspace.flush(snapshot)
                    return
                }
                guard let moved = try await workspace.move(snapshot, to: destination),
                      self.editorSessionID == expectedSessionID else { return }
                let movedURL = moved.session.packageURL
                if movedURL.standardizedFileURL.path != currentURL.standardizedFileURL.path {
                    ProjectStore.recordMovedRecentProject(from: currentURL, to: movedURL)
                    relocateEditorMedia(for: project, to: moved.session)
                    refreshRecentProjects()
                }
            } catch {
                guard self.editorSessionID == expectedSessionID else { return }
                errorMessage = String(
                    format: appLocalized("重命名项目包失败：%@"),
                    appErrorDescription(error)
                )
            }
        }
    }

    /// Title submission is an explicit save gesture. Bypass the autosave
    /// debounce so pressing Return means the new project name is already on
    /// disk when the field leaves edit mode.
    func flushCurrentProjectInPlace() {
        guard phase == .editor, currentSession != nil else { return }
        let snapshot = project
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await workspace.flush(snapshot)
            } catch {
                errorMessage = String(format: appLocalized("保存项目失败：%@"), appErrorDescription(error))
            }
        }
    }

    func closeProject(resumingLiveInputs: Bool = true, returningTo landing: EditorLanding = .recorder) {
        guard currentSession == nil else {
            errorMessage = "项目保存或关闭屏障尚未完成。"
            return
        }
        cancelPendingRecordingRestart()
        captureSetup.stopPresentation()
        recoveryHeartbeatTask?.cancel()
        recoveryHeartbeatTask = nil
        recordingURL = nil
        cameraRecordingURL = nil
        microphoneRecordingURL = nil
        pointerEvents = []
        startedAt = nil
        isRecordingPaused = false
        pauseStartedAt = nil
        accumulatedPausedDuration = 0
        recorderTransitionStage = .idle
        offersDiscardForUntouchedRecording = false
        currentRecordingHasEditorChanges = false
        project = EditorStylePresetStore.newRecording(capture: configuration)
        captureSetup.reset()
        editorLanding = .recorder
        deferredInputResume = resumingLiveInputs && landing == .home
        if resumingLiveInputs && !deferredInputResume { resumeLiveInputIndicatorsForSetup() }
        phase = .setup
        if landing == .home { WindowCoordinator.showRecorderHome(returningFrom: self) }
        else { refreshRecentProjects() }
    }

    /// Recording suspends camera preview and microphone metering. Returning
    /// to setup must restart them, otherwise the level bar stays dead until
    /// the user manually re-selects the microphone.
    func resumeLiveInputIndicatorsForSetup() {
        deferredInputResume = false
        guard purpose == .recording else { return }
        // start() is idempotent and refreshes the catalog immediately after an
        // editor-only suspension. This avoids retaining device observers while
        // editing without showing stale choices on return to setup.
        captureDeviceLifecycle.start()
        applyRecordingSurfaceDefaults()
        applySavedSystemAudioPreference()
        applySavedMicrophonePreferenceForSetup(clearingError: false)
        if configuration.recordsCamera,
           let cameraID = configuration.cameraDeviceID,
           let device = availableCameras.first(where: { $0.id == cameraID }) {
            selectCamera(device, clearingError: false)
        }
        if configuration.recordsMicrophone,
           microphoneMeterTask == nil,
           let microphoneID = configuration.microphoneDeviceID,
           let device = availableMicrophones.first(where: { $0.id == microphoneID }) {
            startMicrophoneMeter(device)
        }
    }

    func chooseWallpaperAsset() async -> BackgroundSource? {
        guard let currentSession else {
            errorMessage = "请先完成一次真实录制，再把壁纸保存进项目。"
            return nil
        }
        let urls = await AppFilePanel.open { panel in
            panel.title = appLocalized("选择画布背景")
            panel.prompt = appLocalized("使用这个背景")
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            panel.allowedContentTypes = [
                .png, .jpeg, .heic, .tiff, .movie, .mpeg4Movie, .quickTimeMovie,
            ]
        }
        guard let sourceURL = urls?.first,
              self.currentSession?.packageURL == currentSession.packageURL else { return nil }

        do {
            return try importBackgroundAsset(from: sourceURL, session: currentSession)
        } catch {
            errorMessage = appErrorDescription(error)
            return nil
        }
    }

    func chooseOverlayImageAsset() async -> (relativePath: String, url: URL)? {
        guard let currentSession else {
            errorMessage = "请先打开一个可编辑项目。"
            return nil
        }
        let urls = await AppFilePanel.open { panel in
            panel.title = appLocalized("选择贴图")
            panel.prompt = appLocalized("添加")
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            panel.allowedContentTypes = [.png, .jpeg, .heic, .tiff]
        }
        guard let sourceURL = urls?.first,
              self.currentSession?.packageURL == currentSession.packageURL else { return nil }

        do {
            return try ProjectStore.importOverlayImage(
                from: sourceURL,
                session: currentSession
            )
        } catch {
            errorMessage = appErrorDescription(error)
            return nil
        }
    }

    func importOverlayImageFromPasteboard() -> (relativePath: String, url: URL)? {
        guard let currentSession else { return nil }
        let pasteboard = NSPasteboard.general
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL],
           let sourceURL = urls.first {
            do {
                return try ProjectStore.importOverlayImage(
                    from: sourceURL,
                    session: currentSession
                )
            } catch {
                errorMessage = appErrorDescription(error)
                return nil
            }
        }
        guard let image = NSImage(pasteboard: pasteboard),
              let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            return nil
        }
        do {
            return try ProjectStore.importOverlayImage(
                data: png,
                fileExtension: "png",
                session: currentSession
            )
        } catch {
            errorMessage = appErrorDescription(error)
            return nil
        }
    }

    private func importBackgroundAsset(
        from sourceURL: URL,
        session: RecordingSession
    ) throws -> BackgroundSource {
        if SystemWallpaperLibrary.isVideoURL(sourceURL) {
            let imported = try ProjectStore.importBackgroundVideo(
                from: sourceURL,
                session: session
            )
            return .projectVideo(relativePath: imported.relativePath)
        }
        let imported = try ProjectStore.importWallpaper(from: sourceURL, session: session)
        return .projectImage(relativePath: imported.relativePath)
    }

    /// SRC-001: copy the actual media files used by the current editor into a
    /// user-selected folder. This is intentionally not a rendered export: no
    /// timeline edits, scaling, color conversion or audio mixing are applied.
    func exportCurrentProjectSourceMedia() {
        guard phase == .editor,
              !isMediaExchangeRunning,
              let screen = recordingURL else { return }
        let sessionID = editorSessionID
        AppFilePanel.open(configure: { panel in
            panel.title = appLocalized("选择源文件导出文件夹")
            panel.prompt = appLocalized("导出到这里")
            panel.directoryURL = AppPreferences.exportDirectoryURL
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
        }) { [weak self] urls in
            guard let self, let destination = urls?.first,
                  self.editorSessionID == sessionID else { return }
            self.exportCurrentProjectSourceMedia(into: destination, screen: screen)
        }
    }

    private func exportCurrentProjectSourceMedia(into destination: URL, screen: URL) {

        guard let session = currentSession else { return }
        let sources = ProjectSourceMediaFiles(screen: screen, camera: cameraRecordingURL,
            microphone: microphoneRecordingURL,
            pointer: project.media?.pointerEvents.flatMap { ProjectStore.resolveMediaPath($0.relativePath, session: session) })
        let additional: [(name: String, files: ProjectSourceMediaFiles)]
        do {
            additional = try project.additionalSources.map { source in
                func url(_ reference: ProjectMediaReference?) throws -> URL? {
                    guard let reference else { return nil }
                    guard let url = ProjectStore.resolveMediaPath(reference.relativePath, session: session) else {
                        throw RecordingImportError.missingFile(reference.relativePath)
                    }
                    return url
                }
                guard let screen = try url(source.media.screen) else { throw RecordingImportError.missingRecording }
                return try (source.name, ProjectSourceMediaFiles(screen: screen, camera: url(source.media.camera),
                    microphone: url(source.media.microphone), pointer: url(source.media.pointerEvents)))
            }
        } catch { errorMessage = appErrorDescription(error); return }
        let title = project.title
        isMediaExchangeRunning = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { isMediaExchangeRunning = false }
            do {
                let folder = try await Task.detached(priority: .userInitiated) {
                    try ProjectMediaExchange.exportSources(
                        sources,
                        projectTitle: title,
                        additionalRecordings: additional,
                        into: destination
                    )
                }.value
                NSWorkspace.shared.activateFileViewerSelecting([folder])
            } catch {
                errorMessage = String(format: appLocalized("导出源文件失败：%@"), appErrorDescription(error))
            }
        }
    }

    /// Lets the user choose where saved projects land (另存为/保存后的项目包).
    func chooseProjectsFolder() {
        AppFilePanel.open(configure: { panel in
            panel.title = appLocalized("选择项目保存位置")
            panel.prompt = appLocalized("选择")
            panel.message = appLocalized("后续录制的项目会自动保存到所选文件夹。")
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            if let customPath = UserDefaults.standard.string(
                forKey: ProjectStore.projectsFolderDefaultsKey
            ) {
                panel.directoryURL = URL(fileURLWithPath: customPath, isDirectory: true)
            } else {
                panel.directoryURL = ProjectStore.savedProjectsFolder
            }
        }) { [weak self] urls in
            guard let self, let url = urls?.first else { return }
            self.applyProjectsFolder(url)
        }
    }

    private func applyProjectsFolder(_ url: URL) {
        do {
            try ProjectStore.setSavedProjectsFolder(url)
            recordingDestinationName = ProjectStore.savedProjectsFolder.lastPathComponent
            refreshRecentProjects()
        } catch {
            errorMessage = String(format: appLocalized("无法设置项目保存位置：%@"), appErrorDescription(error))
        }
    }

    func openProjectPicker() {
        AppFilePanel.open(configure: { panel in
            panel.title = String(format: appLocalized("打开 %@ 项目"), AppIdentity.displayName)
            panel.prompt = appLocalized("打开")
            panel.message = appLocalized("选择要继续编辑的项目")
            panel.directoryURL = ProjectStore.savedProjectsFolder
            EditorImportFileTypes.configure(panel, extensions: ["dogscproject", "silkyproject"])
        }) { [weak self] urls in
            guard let self, let selectedURL = urls?.first else { return }
            let packageURL = selectedURL.lastPathComponent == "project.json"
                ? selectedURL.deletingLastPathComponent() : selectedURL
            self.requestOpenProject(at: packageURL)
        }
    }

    func openMostRecentProject() {
        guard let url = recentProjects.first else { return }
        requestOpenProject(at: url)
    }

    func recoverMostRecentProject() {
        guard let url = recoverableProjects.first else { return }
        requestOpenProject(at: url)
    }

    func openScreenRecordingSettings() {
        openPrivacySettings(section: "Privacy_ScreenCapture")
    }

    func openCameraPrivacySettings() {
        openPrivacySettings(section: "Privacy_Camera")
    }

    func openMicrophonePrivacySettings() {
        openPrivacySettings(section: "Privacy_Microphone")
    }

    @discardableResult
    private func openPrivacySettings(section: String) -> Bool {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?\(section)"
        ) else { return false }
        return NSWorkspace.shared.open(url)
    }

    func requestOpenProject(at packageURL: URL) {
        if WindowCoordinator.routeProjectOpen(at: packageURL, from: self) { return }
        if purpose == .editing, exporter.isExporting || isMediaExchangeRunning {
            errorMessage = "请先完成当前项目的打开、保存或导出操作。"
            return
        }
        switch phase {
        case .setup:
            beginProjectOpen(at: packageURL, projectToFlush: nil)
        case .editor:
            let projectSnapshot = project
            beginProjectOpen(
                at: packageURL,
                projectToFlush: currentSession == nil ? nil : projectSnapshot
            )
        case .recordingComplete:
            // Finder, recent projects and menu commands must not replace a
            // take while its completion decision is still pending.
            WindowCoordinator.bringCurrentWindowFront()
        case .preparing, .recording, .finishing:
            errorMessage = "录制准备、录制或写入期间不能打开其他项目。请先结束当前操作。"
        }
    }

    /// Rebinds immutable editor inputs after a project package move. Save As
    /// and in-place rename share this path so screen, camera, microphone and
    /// package-relative assets all switch generations together.
    func relocateEditorMedia(
        for project: RecorderProject,
        to session: RecordingSession
    ) {
        ProjectFiles.setPackage(session.packageURL)
        recordingURL = ProjectStore.resolve(
            relativePath: project.media?.screen.relativePath,
            session: session
        )
        cameraRecordingURL = ProjectStore.resolve(
            relativePath: project.media?.camera?.relativePath,
            session: session
        )
        microphoneRecordingURL = ProjectStore.resolve(
            relativePath: project.media?.microphone?.relativePath,
            session: session
        )
        editorContextRevision &+= 1
    }

    private func beginProjectOpen(
        at packageURL: URL,
        projectToFlush: RecorderProject?
    ) {
        guard projectOpenTask == nil else { return }
        let fromHome = phase == .setup && WindowCoordinator.isOnWelcomePage(self)
        recorderTransitionStage = .openingEditor
        phase = .finishing
        projectOpenTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { projectOpenTask = nil }

            if let projectToFlush {
                do {
                    guard try await workspace.flushAndInvalidate(projectToFlush) != nil else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    errorMessage = String(format: appLocalized("打开新项目前无法安全保存当前项目：%@"), appErrorDescription(error))
                    recorderTransitionStage = .idle
                    phase = .editor
                    return
                }
            }

            guard !Task.isCancelled else { return }
            suspendLiveInputIndicators()
            captureSetup.reset()
            let openStarted = ContinuousClock.now
            func milestone(_ name: String) {
                let elapsed = ContinuousClock.now - openStarted
                performanceLog.notice("open \(name, privacy: .public): \(Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000), privacy: .public)ms")
            }
            let loader = Task.detached(priority: .userInitiated) {
                try await ProjectOpenSnapshot.load(at: packageURL)
            }
            do {
                let loaded = try await withTaskCancellationHandler {
                    try await loader.value
                } onCancel: {
                    loader.cancel()
                }
                milestone("snapshot loaded")
                try Task.checkCancellation()
                try applyProjectOpenSnapshot(loaded)
                if fromHome { editorLanding = .home }
                milestone("project applied")
                recorderTransitionStage = .idle
            } catch is CancellationError {
                return
            } catch {
                projectOpenLogger.error(
                    "project open failed url=\(packageURL.path, privacy: .private) error=\(String(reflecting: error), privacy: .public)"
                )
                // While Home is up, the recording panel is hidden. Anchor
                // failures to the visible window, with a path to another file.
                let message = ProjectOpenSnapshot.failureDescription(error)
                let keepHome = fromHome && WindowCoordinator.isOnWelcomePage(self)
                editorLanding = .recorder
                if keepHome { deferredInputResume = true }
                else { resumeLiveInputIndicatorsForSetup() }
                recorderTransitionStage = .idle
                phase = .setup
                if error is RecordingRecoveryError, purpose == .recording {
                    presentRecoveryFailure(at: packageURL)
                } else if !WindowCoordinator.showWelcomeOpenError(message, url: packageURL, for: self) {
                    errorMessage = message
                }
            }
        }
    }

    private func presentRecoveryFailure(at url: URL) {
        let package = url.lastPathComponent == "project.json" ? url.deletingLastPathComponent() : url
        let candidates = recoverableProjects
        let next: URL?
        if candidates.count > 1, let index = candidates.firstIndex(where: {
            $0.standardizedFileURL == package.standardizedFileURL
        }) {
            next = candidates[(index + 1) % candidates.count]
        } else {
            next = candidates.first { $0.standardizedFileURL != package.standardizedFileURL }
        }
        var actions: [AppDialog.Action] = [
            .init(id: "cancel", title: "取消", role: .cancel),
            .init(id: "reveal", title: "在访达中显示")
        ]
        if next != nil { actions.append(.init(id: "next", title: "恢复其他录制")) }
        actions.append(.init(id: "retry", title: "重试", role: .primary))
        AppDialogPresenter.present(AppDialog(
            title: "暂时无法恢复录制",
            message: RecordingRecoveryError.unreadableRecording.localizedDescription,
            symbol: "exclamationmark.triangle", itemTitle: package.lastPathComponent, actions: actions
        )) { [weak self] response in
            guard let self, phase == .setup else { return }
            switch response.actionID {
            case "reveal": NSWorkspace.shared.activateFileViewerSelecting([package])
            case "retry": requestOpenProject(at: package)
            case "next":
                if let next { requestOpenProject(at: next) }
            default: break
            }
        }
    }

    private func applyProjectOpenSnapshot(
        _ loaded: ProjectOpenSnapshot
    ) throws {
        ProjectStore.registerRecentProject(loaded.normalizedURL)
        workspace.activate(
            session: loaded.session,
            isSaved: loaded.isSaved
        )
        project = loaded.project
        offersDiscardForUntouchedRecording = false
        currentRecordingHasEditorChanges = false
        // REC-003: opening an old editing project must not silently switch the
        // next live recording back to its historical/missing codec.
        var nextCaptureConfiguration = loaded.project.capture
        nextCaptureConfiguration.captureCodec = captureSetup.configuration.captureCodec
        captureSetup.replaceConfiguration(nextCaptureConfiguration)
        recordingURL = loaded.recordingURL
        cameraRecordingURL = loaded.cameraRecordingURL
        microphoneRecordingURL = loaded.microphoneRecordingURL
        pointerEvents = loaded.pointerEvents
        errorMessage = loaded.warnings.isEmpty
            ? nil
            : String(format: appLocalized("项目已打开，但%@"), loaded.warnings.joined(separator: " "))
        exporter.resetResultForNewEditorSession()
        editorSessionID = UUID()
        phase = .editor
        if let verified = loaded.verifiedRecovery {
            do {
                try ProjectStore.markRecovered(session: loaded.session, verified: verified)
            } catch {
                // The project is already active. Keep it open and leave the
                // recovery entry intact if the journal cannot be updated.
                let notice = appLocalized("项目已打开，但恢复记录未能更新。请另存项目并检查录制画面。")
                errorMessage = [errorMessage, notice].compactMap { $0 }.joined(separator: " ")
            }
        }
        refreshRecentProjects()
    }

    func refreshRecentProjects() {
        projectCatalogRefreshGeneration &+= 1
        let generation = projectCatalogRefreshGeneration
        projectCatalogRefreshTask?.cancel()
        let loader = Task.detached(priority: .utility) {
            ProjectCatalogSnapshot.load()
        }
        projectCatalogRefreshTask = Task { @MainActor [weak self] in
            guard let self else {
                loader.cancel()
                return
            }
            defer {
                if projectCatalogRefreshGeneration == generation {
                    projectCatalogRefreshTask = nil
                }
            }
            let snapshot = await withTaskCancellationHandler {
                await loader.value
            } onCancel: {
                loader.cancel()
            }
            guard !Task.isCancelled,
                  projectCatalogRefreshGeneration == generation else { return }
            recentProjects = snapshot.recent
            recoverableProjects = snapshot.recoverable
        }
    }

    /// The wheel is passive. Camera access starts only after an explicit
    /// request to see the live view. The studio owns its own record key.
    func confirmRecorderChoice(_ choice: CaptureSource) {
        guard phase == .setup, !cameraStudioIsPresented else { return }
        if choice == .cameraOnly {
            RecorderPopoverPresenter.shared.dismissAndPerform { [weak self] in self?.openCameraStudio() }
        } else if let picker = choice.pickerMode {
            selectCaptureSource(picker)
        }
    }

    func selectCaptureSource(_ source: RecorderSourceMode, intent: CaptureSelectionIntent = .record) {
        cancelPendingRecordingRestart()
        guard phase == .setup else { return }
        RecorderPopoverPresenter.shared.dismiss()
        if source.captureSource.capturesDesktop, !checkRecordingBuild() { return }
        guard hasRequiredRecordingPermissions else {
            captureSetup.stopPresentation()
            beginRequiredPermissionOnboardingIfNeeded()
            return
        }
        captureSetup.selectSource(source, intent: intent)
    }

    func checkRecordingBuild() -> Bool {
        guard RunningAppBuild.current.checkForReplacement() else { return true }
        captureSetup.stopPresentation()
        errorMessage = ScreenCaptureAccessIssue.replacedBuild.localizedDescription
        return false
    }

    func openUpdatedRecorder() {
        guard purpose == .recording, phase == .setup, RunningAppBuild.current.wasReplaced else { return }
        Task { @MainActor [weak self] in
            guard let self, phase == .setup else { return }
            do {
                try await RunningAppBuild.current.openReplacement()
                // Close only an idle, obsolete recorder. Any open editor,
                // unsaved session or background job stays with its owner.
                guard phase == .setup, !cameraStudioIsPresented, currentSession == nil,
                      !WindowCoordinator.hasRecordingProjectEditor, !AgentChatModel.shared.needsTerminationWait,
                      !isMediaExchangeRunning else { return }
                NSApp.terminate(nil)
            } catch {
                errorMessage = appLocalized("无法打开新版。请保存项目，退出旧版后重新打开 DogSC。")
            }
        }
    }

    func refreshCaptureReadiness() {
        refreshRequiredRecordingPermissions()
    }

    func refreshRequiredRecordingPermissions() {
        // An obsolete process must not reset onboarding shared by the new app.
        guard !RunningAppBuild.current.checkForReplacement() else { return }
        captureSetup.refreshReadiness()
        let accessibilityGranted = AXIsProcessTrusted()
        if hasAccessibilityPermission != accessibilityGranted {
            hasAccessibilityPermission = accessibilityGranted
        }

        if !captureReadiness.hasScreenRecordingPermission {
            hasVerifiedScreenRecordingPermission = false
            setRequiredPermissionOnboardingCompleted(false)
        }
        if !hasAccessibilityPermission {
            setRequiredPermissionOnboardingCompleted(false)
        }
        if showsRequiredPermissionGate {
            captureSetup.stopPresentation()
            WindowCoordinator.endCaptureSourceSelection(restoringRecorder: false)
        }
        if hasRequiredRecordingPermissions,
           let message = errorMessage,
           RecorderSetupErrorRecovery.isPermissionMessage(message) {
            errorMessage = nil
        }
    }

    func beginRequiredPermissionOnboardingIfNeeded() {
        refreshRequiredRecordingPermissions()
        guard showsRequiredPermissionGate else { return }
        captureSetup.stopPresentation()
        WindowCoordinator.endCaptureSourceSelection(restoringRecorder: false)
    }

    func resumeRequiredPermissionOnboardingAfterActivation() {
        refreshRequiredRecordingPermissions()
        guard showsRequiredPermissionGate else { return }
        Task { @MainActor [weak self] in
            await self?.verifyRequiredRecordingPermissions()
        }
    }

    /// Refreshes both required permissions without showing another prompt or
    /// modal. The first-run page owns cadence; returning from System Settings
    /// and its one-second idle loop both converge on this same verification.
    func verifyRequiredRecordingPermissions() async {
        guard phase == .setup, !isCheckingRequiredPermissions, !RunningAppBuild.current.wasReplaced else { return }
        captureSetup.refreshReadiness()
        let accessibilityGranted = AXIsProcessTrusted()
        if hasAccessibilityPermission != accessibilityGranted {
            hasAccessibilityPermission = accessibilityGranted
        }

        guard captureReadiness.hasScreenRecordingPermission else {
            hasVerifiedScreenRecordingPermission = false
            setRequiredPermissionOnboardingCompleted(false)
            return
        }

        guard !hasVerifiedScreenRecordingPermission else { return }
        isCheckingRequiredPermissions = true
        defer { isCheckingRequiredPermissions = false }
        do {
            _ = try await ScreenCaptureAccess.content(
                excludingDesktopWindows: false,
                onScreenWindowsOnly: true
            )
            hasVerifiedScreenRecordingPermission = true
        } catch {
            guard !RunningAppBuild.current.wasReplaced, !Task.isCancelled else { return }
            hasVerifiedScreenRecordingPermission = false
            if (error as? ScreenCaptureAccessIssue) == .notAuthorized {
                setRequiredPermissionOnboardingCompleted(false)
            }
        }
    }

    @discardableResult
    func openRequiredPermissionSettings(
        _ permission: RequiredRecordingPermissionKind
    ) -> Bool {
        guard phase == .setup else { return false }
        errorMessage = nil
        captureSetup.stopPresentation()
        WindowCoordinator.endCaptureSourceSelection(restoringRecorder: false)
        // This button has one job: open the exact settings page. Calling the
        // TCC request API here as well presents a second native alert over
        // System Settings and leaves two competing authorization paths.
        guard openPrivacySettings(section: permission.settingsSection) else { return false }
        WindowCoordinator.showPermissionDragAssistant(for: permission)
        return true
    }

    func finishRequiredPermissionOnboarding() {
        guard phase == .setup, hasRequiredRecordingPermissions else { return }
        setRequiredPermissionOnboardingCompleted(true)
        WindowCoordinator.dismissPermissionDragAssistant()
    }

    private func setRequiredPermissionOnboardingCompleted(_ completed: Bool) {
        guard hasCompletedRequiredPermissionOnboarding != completed else { return }
        hasCompletedRequiredPermissionOnboarding = completed
        UserDefaults.standard.set(
            completed,
            forKey: "permissions.required-onboarding-completed"
        )
    }

    func refreshCaptureDevicesInBackground() {
        captureCatalogTask?.cancel()
        captureCatalogTask = Task { @MainActor [weak self, captureSetup] in
            let snapshot = await captureSetup.inputDevices()
            guard !Task.isCancelled, let self else { return }
            self.applyCaptureDeviceCatalog(snapshot)
        }
    }

    // The recording-plan boundary keeps its synchronous identity validation.
    // Toolbar presentation and connection notifications use the async path.
    func refreshCaptureDevices() {
        captureCatalogTask?.cancel()
        applyCaptureDeviceCatalog(CaptureDeviceCatalog.Snapshot(
            screenDevices: CaptureDeviceCatalog.screenDevices(),
            cameras: CaptureDeviceCatalog.videoDevices(),
            microphones: CaptureDeviceCatalog.audioDevices()
        ))
    }

    private func applyCaptureDeviceCatalog(_ snapshot: CaptureDeviceCatalog.Snapshot) {
        let screenDevices = snapshot.screenDevices
        let cameras = snapshot.cameras
        let microphones = snapshot.microphones
        if availableCameras != cameras { availableCameras = cameras }
        if availableMicrophones != microphones { availableMicrophones = microphones }
        if captureSetup.updateScreenDevices(screenDevices) != nil {
            let operation = captureDeviceLifecycle.begin(.screenDevice)
            Task { @MainActor [weak self, recorder = deviceRecorder] in
                guard self?.captureDeviceLifecycle.isCurrent(operation) == true else { return }
                await recorder.releaseDisconnectedDevice()
            }
        }

        if configuration.recordsCamera,
           !availableCameras.contains(where: { $0.id == configuration.cameraDeviceID }) {
            let operation = captureDeviceLifecycle.begin(.camera)
            let disconnectedDeviceName = configuration.cameraDeviceName ?? "摄像头"
            let disconnectedDeviceID = configuration.cameraDeviceID
            cameraPreviewTask?.cancel()
            cameraPreviewTask = nil
            cameraRuntimeFormat = nil
            availableCameraResolutions = []
            _ = captureSetup.clearCamera(ifMatching: disconnectedDeviceID)
            if !cameraStudioIsPresented && (phase == .setup || phase == .preparing || phase == .recording) {
                cameraPreviewController.showDisconnected(
                    deviceName: disconnectedDeviceName
                )
            }
            Task { @MainActor [weak self, recorder = cameraRecorder] in
                guard self?.captureDeviceLifecycle.isCurrent(operation) == true else { return }
                await recorder.releaseDisconnectedDevice()
            }
        }
        if configuration.recordsMicrophone,
           !availableMicrophones.contains(where: { $0.id == configuration.microphoneDeviceID }) {
            let operation = captureDeviceLifecycle.begin(.microphone)
            let disconnectedDeviceID = configuration.microphoneDeviceID
            microphoneMeterTask?.cancel()
            microphoneMeterTask = nil
            _ = captureSetup.clearMicrophone(ifMatching: disconnectedDeviceID)
            microphoneInputLevel.update(0)
            Task { @MainActor [weak self, recorder = microphoneRecorder] in
                guard self?.captureDeviceLifecycle.isCurrent(operation) == true else { return }
                await recorder.releaseDisconnectedDevice()
            }
        }

        restorePreferredCaptureDevicesIfAvailable()
        if phase == .setup,
           configuration.recordsCamera,
           let cameraID = configuration.cameraDeviceID,
           availableCameras.contains(where: { $0.id == cameraID }) {
            refreshAvailableCameraResolutions(deviceUniqueID: cameraID)
        } else if !configuration.recordsCamera, !availableCameraResolutions.isEmpty {
            availableCameraResolutions = []
        }
    }

    var preferredStudioCamera: CaptureDeviceInfo? {
        let preferredID = UserDefaults.standard.string(forKey: CaptureDevicePreferenceKey.cameraID)
        return availableCameras.first { $0.id == preferredID } ?? availableCameras.first
    }

    func openCameraStudio() {
        guard purpose == .recording, phase == .setup, !cameraStudioIsPresented else { return }
        if deferredInputResume { resumeLiveInputIndicatorsForSetup() }
        cameraBeforeStudio = availableCameras.first { $0.id == configuration.cameraDeviceID }
        resolutionBeforeStudio = configuration.cameraCaptureResolution
        cameraStudioIsPresented = true
        captureSetup.stopPresentation()
        cameraPreviewController.releaseResources()
        if !configuration.recordsCamera, let device = preferredStudioCamera { selectCamera(device) }
        refreshCaptureDevicesInBackground()
    }

    func leaveCameraStudio() {
        guard cameraStudioIsPresented else { return }
        cancelPendingRecordingRestart()
        let device = availableCameras.first { $0.id == cameraBeforeStudio?.id }
        // Restore only the camera input the studio borrowed. The saved take
        // already owns its own configuration and camera appearance.
        let canReusePreview = device != nil && configuration.cameraDeviceID == device?.id
            && configuration.cameraCaptureResolution == resolutionBeforeStudio && cameraRuntimeFormat != nil
        captureSetup.setCamera(device)
        captureSetup.setCameraCaptureResolution(resolutionBeforeStudio)
        if phase == .setup {
            if canReusePreview { cameraPreviewController.showPreview() }
            else { selectCamera(device, clearingError: false) }
        }
        cameraStudioIsPresented = false
        cameraBeforeStudio = nil
        resolutionBeforeStudio = nil
    }

    func setRecordingBeautyEnabled(_ enabled: Bool) {
        let defaults = UserDefaults.standard
        let key = "recording.camera-last-enabled-beauty"
        if enabled {
            recordingCameraBeauty = defaults.data(forKey: key)
                .flatMap { try? JSONDecoder().decode(CameraBeautySettings.self, from: $0) }
                ?? CameraBeautySettings(smoothing: 0.25, whitening: 0.1)
        } else {
            if recordingCameraBeauty.isEnabled {
                defaults.set(try? JSONEncoder().encode(recordingCameraBeauty), forKey: key)
            }
            recordingCameraBeauty = CameraBeautySettings()
        }
    }

    func selectCamera(_ device: CaptureDeviceInfo?) {
        selectCamera(device, clearingError: true)
    }

    private func selectCamera(_ device: CaptureDeviceInfo?, clearingError: Bool) {
        cancelPendingRecordingRestart()
        let operation = captureDeviceLifecycle.begin(.camera)
        cameraPreviewTask?.cancel()
        cameraPreviewTask = nil
        captureSetup.setCamera(device)
        cameraRuntimeFormat = nil
        refreshAvailableCameraResolutions(deviceUniqueID: device?.id)
        if !cameraStudioIsPresented { saveCameraPreference(device) }
        if clearingError { errorMessage = nil }
        if let device {
            startCameraPreview(device, operation: operation)
        } else {
            cameraRecorder.onRuntimeFormatChange = nil
            cameraPreviewController.hide()
            Task { @MainActor [weak self, recorder = cameraRecorder] in
                guard self?.captureDeviceLifecycle.isCurrent(operation) == true else { return }
                await recorder.stopPreview()
            }
        }
    }

    func selectCameraCaptureResolution(_ resolution: CameraCaptureResolution?) {
        guard phase == .setup,
              let deviceID = configuration.cameraDeviceID,
              let device = availableCameras.first(where: { $0.id == deviceID }) else { return }
        cancelPendingRecordingRestart()
        let operation = captureDeviceLifecycle.begin(.camera)
        cameraPreviewTask?.cancel()
        cameraPreviewTask = nil
        captureSetup.setCameraCaptureResolution(resolution)
        cameraRuntimeFormat = nil
        errorMessage = nil
        startCameraPreview(device, operation: operation)
    }

    func selectMicrophone(_ device: CaptureDeviceInfo?) {
        selectMicrophone(device, clearingError: true)
    }

    private func selectMicrophone(_ device: CaptureDeviceInfo?, clearingError: Bool) {
        let operation = captureDeviceLifecycle.begin(.microphone)
        microphoneMeterTask?.cancel()
        microphoneMeterTask = nil
        microphoneInputLevel.update(0)
        captureSetup.setMicrophone(device)
        saveMicrophonePreference(device)
        if clearingError { errorMessage = nil }
        if let device {
            startMicrophoneMeter(device, operation: operation)
        } else {
            Task { @MainActor [weak self, recorder = microphoneRecorder] in
                guard self?.captureDeviceLifecycle.isCurrent(operation) == true else { return }
                await recorder.stopMonitoring()
            }
        }
    }

    /// One preference drives the recorder bar, Settings and the status menu.
    /// While editing, changing it only affects the next recording and never
    /// starts a microphone session behind the editor.
    func setDefaultMicrophoneRecordingEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(
            enabled,
            forKey: CaptureDevicePreferenceKey.microphoneEnabled
        )
        guard phase == .setup, !deferredInputResume else { return }
        applySavedMicrophonePreferenceForSetup()
    }

    func setDefaultSystemAudioRecordingEnabled(
        _ enabled: Bool,
        scope: SystemAudioScope? = nil
    ) {
        let defaults = UserDefaults.standard
        defaults.set(
            enabled,
            forKey: CaptureDevicePreferenceKey.systemAudioEnabled
        )
        if let scope {
            defaults.set(
                appLocalized(scope.rawValue),
                forKey: CaptureDevicePreferenceKey.systemAudioScope
            )
        }
        // System-audio selection owns no idle capture graph, so it is safe to
        // keep the setup snapshot current even while the editor is visible.
        guard phase == .setup || phase == .editor else { return }
        captureSetup.setSystemAudio(enabled: enabled, scope: scope)
    }

    func applySavedSystemAudioPreference() {
        var scope = AppPreferences.defaultSystemAudioScope
        if scope == .selectedApplication,
           configuration.selectedApplicationBundleIdentifier == nil {
            scope = .all
        }
        captureSetup.setSystemAudio(
            enabled: AppPreferences.isDefaultSystemAudioRecordingEnabled,
            scope: scope
        )
    }

    private func applySavedMicrophonePreferenceForSetup(clearingError: Bool = true) {
        let enabled = AppPreferences.isDefaultMicrophoneRecordingEnabled
        guard enabled else {
            if configuration.recordsMicrophone {
                selectMicrophone(nil, clearingError: clearingError)
            }
            return
        }
        if configuration.recordsMicrophone,
           let selectedID = configuration.microphoneDeviceID,
           availableMicrophones.contains(where: { $0.id == selectedID }) {
            return
        }
        let preferredID = UserDefaults.standard.string(
            forKey: CaptureDevicePreferenceKey.microphoneID
        )
        let device = preferredID.flatMap { preferredID in
            availableMicrophones.first(where: { $0.id == preferredID })
        } ?? availableMicrophones.first
        guard let device else { return }
        selectMicrophone(device, clearingError: clearingError)
    }

    func restorePreferredCaptureDevicesIfAvailable() {
        guard phase.allowsAutomaticLiveInputRestoration, !deferredInputResume else { return }
        // Device restoration also runs after project-open failures. Keep that
        // pending notice until the user acknowledges it or chooses a device.
        let defaults = UserDefaults.standard
        if cameraStudioIsPresented, !configuration.recordsCamera, let camera = preferredStudioCamera {
            selectCamera(camera, clearingError: false)
        } else if !configuration.recordsCamera,
           defaults.bool(forKey: CaptureDevicePreferenceKey.cameraEnabled),
           let preferredID = defaults.string(forKey: CaptureDevicePreferenceKey.cameraID),
           let device = availableCameras.first(where: { $0.id == preferredID }) {
            selectCamera(device, clearingError: false)
        }
        if !configuration.recordsMicrophone,
           defaults.bool(forKey: CaptureDevicePreferenceKey.microphoneEnabled) {
            let preferredID = defaults.string(
                forKey: CaptureDevicePreferenceKey.microphoneID
            )
            let device = preferredID.flatMap { preferredID in
                availableMicrophones.first(where: { $0.id == preferredID })
            } ?? availableMicrophones.first
            if let device { selectMicrophone(device, clearingError: false) }
        }
    }

    func saveCameraPreference(_ device: CaptureDeviceInfo?) {
        let defaults = UserDefaults.standard
        defaults.set(device != nil, forKey: CaptureDevicePreferenceKey.cameraEnabled)
        if let device {
            defaults.set(device.id, forKey: CaptureDevicePreferenceKey.cameraID)
            defaults.set(device.name, forKey: CaptureDevicePreferenceKey.cameraName)
        } else {
            defaults.removeObject(forKey: CaptureDevicePreferenceKey.cameraID)
            defaults.removeObject(forKey: CaptureDevicePreferenceKey.cameraName)
        }
    }

    func saveMicrophonePreference(_ device: CaptureDeviceInfo?) {
        let defaults = UserDefaults.standard
        defaults.set(device != nil, forKey: CaptureDevicePreferenceKey.microphoneEnabled)
        if let device {
            defaults.set(device.id, forKey: CaptureDevicePreferenceKey.microphoneID)
            defaults.set(device.name, forKey: CaptureDevicePreferenceKey.microphoneName)
        }
    }

    private func refreshAvailableCameraResolutions(deviceUniqueID: String?) {
        cameraResolutionTask?.cancel()
        cameraResolutionTask = nil
        if cameraResolutionDeviceID != deviceUniqueID {
            cameraResolutionDeviceID = deviceUniqueID
            availableCameraResolutions = []
        }
        guard let deviceUniqueID else { return }
        cameraResolutionTask = Task { @MainActor [weak self] in
            let resolutions = await CaptureDeviceCatalog.resolutionsForUI(deviceUniqueID: deviceUniqueID)
            guard !Task.isCancelled, let self,
                  self.configuration.recordsCamera,
                  self.configuration.cameraDeviceID == deviceUniqueID else { return }
            if self.availableCameraResolutions != resolutions {
                self.availableCameraResolutions = resolutions
            }
        }
    }
}
