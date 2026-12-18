import AVFoundation
import AppKit
import RecorderCore
import SwiftUI
import UniformTypeIdentifiers

struct EditorRecordingImportSheet: View {
    let previews: [RecordingImportPreview]
    let perform: (RecordingProjectImportOptions) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var copyCost: RecordingImportCopyCost?
    @State private var options = RecordingProjectImportOptions()
    @State private var busy = false
    @State private var errorMessage: String?

    private var additionalCount: Int { previews.reduce(0) { $0 + $1.otherRecordings.count } }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            VStack(alignment: .leading, spacing: 6) {
                Text(previews.count == 1 ? appLocalized("导入录屏项目")
                     : String(format: appLocalized("导入 %ld 个录屏项目"), previews.count))
                    .font(.appUI(size: 17, weight: .semibold))
                note(appLocalized("只导入录制和标记，来源项目的剪辑、字幕和其他素材保持独立。"))
            }
            if previews.count <= 3 {
                VStack(spacing: 6) { ForEach(previews) { projectCard($0) } }
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) { ForEach(previews) { projectCard($0) } }
                }
                .frame(height: 246)
            }
            if additionalCount > 0 {
                EditorToggle(isOn: $options.includesOtherRecordings,
                    title: String(format: appLocalized("同时导入来源项目中的其他 %ld 段录制"), additionalCount))
                    .disabled(busy)
            }
            VStack(alignment: .leading, spacing: 9) {
                EditorSegmentedControl(options: [true, false],
                    title: { $0 ? "独立保存" : "引用原文件" },
                    icon: { $0 ? "doc.on.doc" : "link" }, selection: $options.copiesMedia)
                    .disabled(busy)
                HStack(alignment: .top, spacing: 7) {
                    EditorSymbol(options.copiesMedia ? "folder" : "link", size: 13)
                        .foregroundStyle(EditorTheme.secondaryText).frame(height: 17)
                    if !options.copiesMedia {
                        note(appLocalized("不复制录制。移动、删除来源项目或断开磁盘后，素材将无法使用。"))
                    } else if let copyCost, copyCost.crossesVolumes, copyCost.bytes > 0 {
                        note(String(format: appLocalized("与本项目不在同一磁盘，导入会复制约 %@ 素材。"),
                                    ByteCountFormatter.string(fromByteCount: copyCost.bytes, countStyle: .file)))
                    } else {
                        note(appLocalized("移走来源项目也能用。同一磁盘支持时，两个项目共享存储空间。"))
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 35, alignment: .topLeading)
            }
            if let errorMessage {
                Text(errorMessage).font(.appUI(size: 12)).foregroundStyle(EditorTheme.destructiveText)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                if busy { ActivityRing() }
                Text(appLocalized(busy ? "正在导入录制…" : "一步导入，⌘Z 可撤销"))
                    .font(EditorTypography.helper).foregroundStyle(EditorTheme.secondaryText)
                Spacer(minLength: 0)
                Button(appLocalized("取消")) { dismiss() }
                    .buttonStyle(.editorGhost).disabled(busy).keyboardShortcut(.cancelAction)
                Button(appLocalized("导入")) {
                    guard !busy else { return }
                    let selection = options
                    busy = true
                    errorMessage = nil
                    Task { @MainActor in
                        defer { busy = false }
                        do {
                            try await perform(selection)
                            dismiss()
                        } catch { errorMessage = appErrorDescription(error) }
                    }
                }
                .buttonStyle(.editorPrimary(minHeight: 32))
                .disabled(busy || previews.isEmpty).keyboardShortcut(.defaultAction)
            }
        }
        .foregroundStyle(EditorTheme.primaryText)
        .padding(22).frame(width: 472)
        .background(EditorTheme.panelRaised)
        .appControlFocusAppearance()
        .interactiveDismissDisabled(busy)
        .task(id: options.includesOtherRecordings) {
            copyCost = nil
            let previews = previews, destination = ProjectFiles.package, include = options.includesOtherRecordings
            let cost = await Task.detached {
                RecordingProjectImporter.copyCost(of: previews, into: destination, includingOthers: include)
            }.value
            if !Task.isCancelled { copyCost = cost }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.appUI(size: 12)).foregroundStyle(EditorTheme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func projectCard(_ preview: RecordingImportPreview) -> some View {
        let primary = preview.project.sources
        let sources = options.includesOtherRecordings ? primary + preview.otherRecordings : primary
        let file = preview.project.media.map { media in
            let isCamera = preview.project.capture.source == .cameraOnly
            return isCamera ? (media.camera ?? media.screen) : media.screen
        }
        return HStack(spacing: 12) {
            RecordingSourceThumbnail(url: file.flatMap {
                ProjectStore.resolveMediaPath($0.relativePath, session: RecordingSession(packageURL: preview.packageURL))
            }).frame(width: 94, height: 58).clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: preview.name).font(.appUI(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                Text(metadata(preview)).font(.appUI(size: 11)).monospacedDigit().foregroundStyle(EditorTheme.secondaryText)
                HStack(spacing: 10) {
                    if sources.contains(where: { $0.media.pointerEvents != nil }) { chip("鼠标", symbol: "cursorarrow") }
                    if sources.contains(where: { $0.media.microphone != nil }) { chip("麦克风", symbol: "mic") }
                    if sources.contains(where: { $0.media.camera != nil }) { chip("摄像头", symbol: "video") }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10).background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 11))
    }

    private func metadata(_ preview: RecordingImportPreview) -> String {
        var details = [RecordingSourcePresentation.duration(preview.outputDuration)]
        if let size = preview.sourceSizes[RecordingSource.primaryID], size.width > 0, size.height > 0 {
            details.append("\(Int(size.width)) × \(Int(size.height))")
        }
        if preview.frameRate > 0 { details.append("\(preview.frameRate) fps") }
        return details.joined(separator: "  ·  ")
    }

    private func chip(_ title: String, symbol: String) -> some View {
        HStack(spacing: 4) {
            EditorSymbol(symbol, size: 12)
            Text(appLocalized(title))
        }.font(.appUI(size: 11)).foregroundStyle(EditorTheme.bodyText)
    }
}

struct RecordingSourceThumbnail: View {
    let url: URL?
    @State private var image: NSImage?
    var body: some View {
        let resolved = image ?? url.flatMap { MediaThumbnailCache.shared.cachedRecordingThumbnail(for: $0) }
        GeometryReader { geometry in
            ZStack {
                RecordingDesign.fill
                if let resolved { Image(nsImage: resolved).resizable().scaledToFill() }
            }.frame(width: geometry.size.width, height: geometry.size.height).clipped()
        }
        .task(id: url) {
            guard let url else { image = nil; return }
            if let cached = MediaThumbnailCache.shared.cachedRecordingThumbnail(for: url) {
                if image !== cached { image = cached }
                return
            }
            image = nil
            if let loaded = await MediaThumbnailCache.shared.recordingThumbnail(for: url), !Task.isCancelled {
                image = loaded
            }
        }
    }
}

enum RecordingSourcePresentation {
    static func duration(_ seconds: Double) -> String {
        let whole = max(Int(seconds.isFinite ? seconds : 0), 0)
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }
}

extension EditorView {
    func chooseRecordingProject() {
        guard pendingRecordingImport == nil, recordingImportTask == nil else { return }
        EditorImportFilePicker.choose(
            directory: hostActions.projectPackageURL()?.deletingLastPathComponent() ?? ProjectStore.savedProjectsFolder,
            extensions: ["dogscproject"]
        ) { urls in prepareRecordingImports(urls, at: nil) }
    }
    func prepareRecordingImports(_ urls: [URL], at time: TimeInterval?) {
        guard !urls.isEmpty else { return }
        guard pendingRecordingImport == nil, recordingImportTask == nil else {
            queuedRecordingImports.append((urls, time)); return
        }
        resolveExternalAction(.importRecording)
        playbackController.pause()
        recordingImportTask = Task { @MainActor in
            defer {
                recordingImportTask = nil
                if pendingRecordingImport == nil, !Task.isCancelled { advanceRecordingImportQueue() }
            }
            do {
                guard let package = hostActions.projectPackageURL() else { throw RecordingImportError.changed }
                let project = editorStore.project
                let generation = editorStore.recordingImportGeneration
                var previews: [RecordingImportPreview] = []
                var existingID: UUID?
                for url in urls {
                    try Task.checkCancellation()
                    switch try await RecordingProjectImporter.inspect(url, existingIn: project, destination: package) {
                    case let .existing(id): if existingID == nil { existingID = id }
                    case let .new(preview): previews.append(preview)
                    }
                }
                try Task.checkCancellation()
                guard editorStore.recordingImportGeneration == generation, editorStore.project == project else {
                    throw RecordingImportError.changed
                }
                if previews.isEmpty, let existingID { editorStore.revealRecording(existingID) }
                else { pendingRecordingImport = RecordingImportBatch(previews: previews) }
            } catch is CancellationError { }
            catch { hostActions.reportError(appErrorDescription(error)) }
        }
    }
    func advanceRecordingImportQueue() {
        guard pendingRecordingImport == nil, recordingImportTask == nil, !queuedRecordingImports.isEmpty else { return }
        let next = queuedRecordingImports.removeFirst()
        prepareRecordingImports(next.0, at: next.1)
    }

}

extension EditorView {
    var recentProjectsPanel: some View {
        EditorRecentProjects(destination: hostActions.projectPackageURL(), store: editorStore) { url in
            selectedRecentProject = url
            showsRecentProjects = false
        } importRecording: { url in
            guard let package = hostActions.projectPackageURL() else { throw RecordingImportError.changed }
            let generation = editorStore.recordingImportGeneration
            let current = editorStore.project
            let candidate = try await RecordingProjectImporter.inspect(url, existingIn: current, destination: package)
            try Task.checkCancellation()
            guard generation == editorStore.recordingImportGeneration, current == editorStore.project,
                  hostActions.projectPackageURL() == package else { throw RecordingImportError.changed }
            switch candidate {
            case .existing(let id):
                editorStore.revealRecording(id)
            case .new(let preview):
                _ = try await editorStore.importRecordingProject(preview, into: package,
                    sourceDurations: mediaSession.sourceDurations, options: RecordingProjectImportOptions())
            }
        }
    }

    func openSelectedProject() {
        guard let url = selectedRecentProject else { return }
        selectedRecentProject = nil
        WindowCoordinator.prepareExternalProjectPresentation()
        WindowCoordinator.activeEditorModel?.requestOpenProject(at: url)
    }
}
