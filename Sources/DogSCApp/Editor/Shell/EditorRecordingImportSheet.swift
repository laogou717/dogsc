import AVFoundation
import AppKit
import RecorderCore
import SwiftUI
import UniformTypeIdentifiers

struct EditorRecordingImportSheet: View {
    let previews: [RecordingImportPreview]
    let perform: (RecordingProjectImportOptions) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var copyCost = RecordingImportCopyCost()
    @State private var options = RecordingProjectImportOptions()
    @State private var busy = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(previews.count == 1 ? appLocalized("导入录屏项目")
                     : String(format: appLocalized("导入 %ld 个录屏项目"), previews.count))
                    .font(.appUI(size: 17, weight: .semibold))
                Text(appLocalized("只导入录制和标记，来源项目的剪辑、字幕和其他素材保持独立。"))
                    .font(.appUI(size: 12.5)).foregroundStyle(RecordingDesign.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }.padding(.horizontal, 20).padding(.top, 18)
            VStack(spacing: 0) {
                importGroup {
                    if previews.count == 1, let preview = previews.first {
                        projectCard(preview)
                    } else {
                        ScrollView {
                            VStack(spacing: 8) {
                                ForEach(previews) { projectCard($0) }
                            }
                        }
                        .frame(height: CGFloat(min(previews.count, 3)) * 92 - 8)
                    }
                }
                importGroup(divider: false) {
                    VStack(alignment: .leading, spacing: 9) {
                        let count = previews.reduce(0) { $0 + $1.otherRecordings.count }
                        if count > 0 {
                            Toggle(String(format: appLocalized("同时导入来源项目中的其他 %ld 段录制"), count),
                                   isOn: $options.includesOtherRecordings)
                                .toggleStyle(.checkbox)
                                .font(.appUI(size: 12.5, weight: .medium))
                        }
                        EditorSegmentedControl(options: [true, false],
                            title: { $0 ? "独立保存" : "引用原文件" },
                            icon: { $0 ? "doc.on.doc" : "link" }, selection: $options.copiesMedia)
                        if !options.copiesMedia {
                            note(appLocalized("不复制录制。移动、删除来源项目或断开磁盘后，素材将无法使用。"))
                        } else if copyCost.crossesVolumes, copyCost.bytes > 0 {
                            note(String(format: appLocalized("与本项目不在同一磁盘，导入会复制约 %@ 素材。"),
                                        ByteCountFormatter.string(fromByteCount: copyCost.bytes, countStyle: .file)))
                        } else {
                            note(appLocalized("移走来源项目也能用。同一磁盘支持时，两个项目共享存储空间。"))
                        }
                        if let errorMessage { Text(errorMessage).font(.appUI(size: 12)).foregroundStyle(RecorderStyle.destructiveInk) }
                    }
                }
            }.padding(.horizontal, 20).padding(.top, 6).disabled(busy)
            HStack(spacing: 6) {
                Text(appLocalized("一步导入，⌘Z 可撤销")).font(.appUI(size: 12)).foregroundStyle(RecordingDesign.tertiary)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(appLocalized("取消")) { dismiss() }.buttonStyle(.plain).padding(.horizontal, 13).frame(height: 30).disabled(busy).keyboardShortcut(.cancelAction)
                Button(appLocalized("导入")) {
                    busy = true; errorMessage = nil
                    Task { @MainActor in
                        do {
                            try await perform(options)
                            dismiss()
                        } catch { errorMessage = appErrorDescription(error) }
                        busy = false
                    }
                }
                .buttonStyle(.plain).font(.appUI(size: 13, weight: .medium))
                .padding(.horizontal, 13).frame(height: 30)
                .foregroundStyle(RecordingDesign.panel).background(RecordingDesign.ink, in: RoundedRectangle(cornerRadius: 8))
                .disabled(busy).keyboardShortcut(.defaultAction)
            }.padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 18)
        }
        .foregroundStyle(RecordingDesign.ink)
        .frame(width: 460).background(RecordingDesign.raised)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .environment(\.recordingDesignControls, true)
        .interactiveDismissDisabled(busy)
        .task(id: options.includesOtherRecordings) {
            let previews = previews, destination = ProjectFiles.package, include = options.includesOtherRecordings
            let cost = await Task.detached {
                RecordingProjectImporter.copyCost(of: previews, into: destination, includingOthers: include)
            }.value
            if !Task.isCancelled { copyCost = cost }
        }
    }
    private func note(_ text: String) -> some View {
        Text(text).font(.appUI(size: 12)).foregroundStyle(RecordingDesign.tertiary)
            .fixedSize(horizontal: false, vertical: true)
    }
    private func projectCard(_ preview: RecordingImportPreview) -> some View {
        HStack(spacing: 12) {
            RecordingSourceThumbnail(url: preview.project.media.flatMap {
                ProjectStore.resolveMediaPath($0.screen.relativePath, session: RecordingSession(packageURL: preview.packageURL))
            }).frame(width: 96, height: 60).clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 3) {
                Text(preview.name).font(.appUI(size: 14, weight: .semibold)).lineLimit(1)
                Text(metadata(preview)).font(.system(size: 12, design: .monospaced)).foregroundStyle(RecordingDesign.tertiary)
                HStack(spacing: 4) {
                    chip("鼠标", symbol: "cursorarrow", available: preview.project.sources.contains { $0.media.pointerEvents != nil })
                    chip("麦克风", symbol: "mic", available: preview.hasMicrophone)
                    chip("摄像头", symbol: "video", available: preview.hasCamera)
                }
            }
            Spacer(minLength: 0)
        }.padding(12).background(RecordingDesign.fill, in: RoundedRectangle(cornerRadius: 10))
    }
    private func metadata(_ preview: RecordingImportPreview) -> String {
        let size = preview.sourceSizes[RecordingSource.primaryID] ?? .zero
        return "\(RecordingSourcePresentation.duration(preview.outputDuration)) · \(Int(size.width)) × \(Int(size.height)) · \(preview.frameRate) fps"
    }
    private func importGroup<C: View>(divider: Bool = true, @ViewBuilder content: () -> C) -> some View {
        content().frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 12)
            .overlay(alignment: .bottom) { if divider { Rectangle().fill(RecordingDesign.line).frame(height: 1) } }
    }
    private func chip(_ title: String, symbol: String, available: Bool) -> some View {
        HStack(spacing: 4) {
            EditorSymbol(symbol, size: 12)
            Text(appLocalized(title)).strikethrough(!available)
        }.font(.appUI(size: 11.5)).foregroundStyle(RecordingDesign.secondary)
            .padding(.horizontal, 7).frame(height: 20)
            .background(RecordingDesign.fill2, in: RoundedRectangle(cornerRadius: 5)).opacity(available ? 1 : 0.45)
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
