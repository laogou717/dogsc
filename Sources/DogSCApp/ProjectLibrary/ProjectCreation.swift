import AVFoundation
import RecorderCore
import SwiftUI
import UniformTypeIdentifiers

enum ProjectCreation {
    static func empty(title: String, ratio: CanvasAspectRatio, frameRate: OutputFrameRate,
                      in parent: URL) throws -> URL {
        let draft = try Draft(title: title, ratio: ratio, frameRate: frameRate, in: parent)
        defer { draft.discard() }
        return try draft.publish(draft.project)
    }

    /// Publish a single complete package, even when the caller supplies an
    /// initial sequence. An interrupted import leaves no empty project behind.
    static func create(title: String, ratio: CanvasAspectRatio, frameRate: OutputFrameRate,
                       paths: [URL], in parent: URL) async throws -> URL {
        let draft = try Draft(title: title, ratio: ratio, frameRate: frameRate, in: parent)
        defer { draft.discard() }
        let project: RecorderProject
        if paths.isEmpty {
            project = draft.project
        } else {
            project = try await prepare(paths, project: draft.project, session: draft.session).project
        }
        try Task.checkCancellation()
        return try draft.publish(project)
    }

    private struct Draft {
        let project: RecorderProject
        let session: RecordingSession

        init(title: String, ratio: CanvasAspectRatio, frameRate: OutputFrameRate, in parent: URL) throws {
            guard let name = ProjectStore.sanitizedPackageBaseName(title), !name.hasPrefix(".") else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
            let fm = FileManager.default
            let staging = parent.appendingPathComponent(".new-" + UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            try fm.createDirectory(at: staging, withIntermediateDirectories: false)
            do {
                for folder in ["media", "events", "recovery"] {
                    try fm.createDirectory(at: staging.appendingPathComponent(folder), withIntermediateDirectories: false)
                }
            } catch {
                try? fm.removeItem(at: staging)
                throw error
            }
            session = RecordingSession(packageURL: staging)
            var document = RecorderProject(title: name,
                capture: CaptureConfiguration(captureFrameRate: frameRate, recordsSystemAudio: false,
                                              recordsMicrophone: false, recordsCamera: false),
                canvas: CanvasStyle(aspectRatio: ratio, padding: 0, cornerRadius: 0, shadowStrength: 0, insetOpacity: 0),
                exportSettings: ExportSettings(frameRate: frameRate))
            document.awaitingFirstImport = true
            project = document
        }

        func discard() { try? FileManager.default.removeItem(at: session.packageURL) }

        func publish(_ prepared: RecorderProject) throws -> URL {
            var document = prepared
            let parent = session.packageURL.deletingLastPathComponent()
            let fm = FileManager.default
            for index in 1...Int.max {
                let stem = index == 1 ? project.title : "\(project.title)-\(index)"
                let url = parent.appendingPathComponent(stem + ".dogscproject", isDirectory: true)
                if fm.fileExists(atPath: url.path) { continue }
                document.title = stem
                let file = try ProjectStore.stageProject(document, session: session)
                try ProjectStore.commitStagedProject(at: file, session: session)
                do {
                    try fm.moveItem(at: session.packageURL, to: url)
                    return url
                } catch CocoaError.fileWriteFileExists { continue }
            }
            throw CocoaError(.fileWriteFileExists)
        }
    }

    struct Import: Sendable {
        let project: RecorderProject
        let primary: URL
        let directory: URL
    }

    /// Stage the first batch under a new, private directory. The document only
    /// references the batch once every clip has been checked and the save succeeds.
    static func prepare(_ urls: [URL], project: RecorderProject, session: RecordingSession) async throws -> Import {
        guard project.awaitingFirstImport, project.media == nil, !urls.isEmpty else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let folder = "media/" + UUID().uuidString
        let directory = session.packageURL.appendingPathComponent(folder, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        var completed = false
        defer { if !completed { try? fm.removeItem(at: directory) } }
        var next = project
        var primary: URL?
        var imageClock: URL?
        var segments = [RecordingSegment]()
        for (i, url) in urls.enumerated() {
            try Task.checkCancellation()
            guard url.isFileURL, let kind = MediaAssetKind.kind(forExtension: url.pathExtension),
                  kind == .image || kind == .video, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
            else { throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path]) }
            let filename = "\(i + 1)." + url.pathExtension
            let file = directory.appendingPathComponent(filename)
            try fm.copyItem(at: url.resolvingSymlinksInPath(), to: file)
            let path = folder + "/" + filename
            let name = url.lastPathComponent
            if kind == .video {
                let track = try await TimelinePreviewCompositionLoader.loadTrack(at: file, mediaType: .video, role: name)
                let length = track.timeRange.duration.seconds
                guard length.isFinite, length > 0 else { throw CocoaError(.fileReadCorruptFile) }
                if primary == nil {
                    primary = file
                    let audio = try await AVURLAsset(url: file).loadTracks(withMediaType: .audio)
                    next.capture.recordsSystemAudio = !audio.isEmpty
                    segments.append(RecordingSegment(sourceStart: 0, sourceDuration: length))
                    continue
                }
                let size = track.displaySize ?? CGSize(width: 1920, height: 1080)
                let media = InsertedMedia(path: path, fileDuration: length, name: name,
                    sourceAspectRatio: size.width / max(1, size.height))
                segments.append(RecordingSegment(sourceStart: 0, sourceDuration: length, media: media))
            } else {
                guard let info = ImageMediaFrameCache.shared.information(at: file) else { throw CocoaError(.fileReadCorruptFile) }
                if imageClock == nil { imageClock = try await StillVideoMaker.makeImageStandIn(into: directory) }
                guard let imageClock else { throw CocoaError(.fileWriteUnknown) }
                let media = InsertedMedia(path: folder + "/" + imageClock.lastPathComponent,
                    fileDuration: StillVideoMaker.fileDuration, name: name, sourceAspectRatio: info.aspectRatio, imagePath: path)
                segments.append(RecordingSegment(sourceStart: 0, sourceDuration: 3, media: media))
            }
            next.timeline.mediaAssets.append(MediaAsset(path: path, kind: kind, name: name))
        }
        if primary == nil {
            next.exportSettings.resolution = .fullHD
            if next.canvas.aspectRatio == .adaptive {
                let ratio = segments.first?.media?.sourceAspectRatio ?? 1
                next.canvas.aspectRatio = ratio == 1 ? .square : ratio < 1 ? .portrait : .landscape
            }
        }
        guard let source = primary ?? imageClock else { throw CocoaError(.fileReadCorruptFile) }
        next.media = ProjectMediaManifest(screen: ProjectMediaReference(relativePath: folder + "/" + source.lastPathComponent))
        next.awaitingFirstImport = false
        if segments.count > 1 || primary == nil { next.timeline.sourceSequence = .edited(segments) }
        try ProjectValidator.validate(next)
        try Task.checkCancellation()
        completed = true
        return Import(project: next, primary: source, directory: directory)
    }
}

extension AppModel {
    var isImportingFirstBatch: Bool { project.awaitingFirstImport && isMediaExchangeRunning }

    func importFirstMedia(_ urls: [URL]) async throws {
        guard phase == .editor, !isMediaExchangeRunning, !projectTransitionInProgress,
              let session = currentSession, project.awaitingFirstImport else { throw CancellationError() }
        isMediaExchangeRunning = true
        defer { isMediaExchangeRunning = false }
        let original = project
        let id = editorSessionID
        let batch = try await ProjectCreation.prepare(urls, project: original, session: session)
        guard id == editorSessionID, phase == .editor, project == original else {
            try? FileManager.default.removeItem(at: batch.directory)
            throw CancellationError()
        }
        do {
            guard try await workspace.flush(batch.project) != nil, id == editorSessionID else { throw CancellationError() }
        } catch {
            // Only roll back copies if the package still contains the empty document.
            if let saved = try? ProjectStore.loadProject(at: session.packageURL, readOnly: true),
               saved.project.awaitingFirstImport {
                try? FileManager.default.removeItem(at: batch.directory)
            }
            throw error
        }
        project = batch.project
        recordingURL = batch.primary
        editorSessionID = UUID()
    }
}

struct ProjectImportStage: View {
    @ObservedObject var model: AppModel
    @State private var targeted = false
    @State private var error: String?
    private var busy: Bool { model.isMediaExchangeRunning }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                EditorWindowButtons { NSApp.keyWindow }
                Text(verbatim: model.project.title).lineLimit(1).font(.appUI(size: 14, weight: .semibold))
                Spacer()
                Button(appLocalized("项目库")) { ProjectLibraryWindow.shared.show() }
                    .buttonStyle(.plain).foregroundStyle(EditorTheme.focus).disabled(busy)
            }
            .padding(.trailing, 20).frame(height: 54).background(EditorWindowChromeInteraction())
            Divider()
            Spacer()
            VStack(spacing: 17) {
                if busy {
                    ProgressView()
                    Text(appLocalized("正在将素材复制到项目…"))
                } else {
                    AppLineIcon(kind: .importCard, size: 40).foregroundStyle(EditorTheme.focus)
                    Text(appLocalized("将视频或图片拖到这里")).font(.appUI(size: 21, weight: .semibold))
                    Text(appLocalized("素材会复制到项目，并按顺序加入主轨。"))
                        .font(.appUI(size: 13)).foregroundStyle(EditorTheme.secondaryText)
                    Button { choose() } label: {
                        Text(appLocalized("导入素材")).font(.appUI(size: 14, weight: .semibold))
                            .padding(.horizontal, 22).frame(height: 38).foregroundStyle(EditorTheme.onAccentFill)
                            .background(EditorTheme.accent, in: RoundedRectangle(cornerRadius: 10))
                    }.buttonStyle(.plain).keyboardShortcut("i", modifiers: .command)
                    if let error { Text(error).foregroundStyle(EditorTheme.destructiveText).lineLimit(3) }
                }
            }.padding(24).frame(width: 560, height: 312)
            .background(targeted ? EditorTheme.selectionWash : EditorTheme.panelSurface, in: RoundedRectangle(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(targeted ? EditorTheme.focus : EditorTheme.chrome(0.2),
                                                                      style: StrokeStyle(lineWidth: 1.5, dash: [6, 5])))
            Spacer()
            Divider()
            HStack { AppLineIcon(kind: .opening, size: 17); Text(appLocalized("画面")); Divider().frame(height: 64)
                RoundedRectangle(cornerRadius: 8).fill(EditorTheme.controlWell).frame(height: 64)
            }.foregroundStyle(EditorTheme.secondaryText).padding(24)
        }
        .foregroundStyle(EditorTheme.primaryText).background(EditorTheme.backgroundDeep).ignoresSafeArea()
        .dropDestination(for: URL.self) { files, _ in
            guard !busy, !files.isEmpty else { return false }
            accept(files)
            return true
        } isTargeted: { targeted = $0 }
    }

    private func choose() {
        Task {
            if let files = await AppFilePanel.open(configure: { panel in
                panel.allowedContentTypes = ["mov","mp4","m4v","png","jpeg","jpg","heic","gif","webp","tiff"].compactMap { UTType(filenameExtension: $0) }
                panel.allowsMultipleSelection = true
                panel.canChooseDirectories = false
            }) { accept(files) }
        }
    }

    private func accept(_ urls: [URL]) {
        error = nil
        Task {
            do { try await model.importFirstMedia(urls) }
            catch { self.error = appLocalized("无法导入素材。") + appErrorDescription(error) }
        }
    }
}
