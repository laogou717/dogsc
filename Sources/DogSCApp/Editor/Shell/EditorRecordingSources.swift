import AVFoundation
import AppKit
import RecorderCore
import SwiftUI

extension RecordingSourcePresentation {
    static func name(_ source: RecordingSource) -> String {
        source.id == RecordingSource.primaryID ? appLocalized("本项目录制") : source.name
    }

    static func color(_ sourceID: UUID, among sources: [RecordingSource]) -> Color? {
        guard sourceID != RecordingSource.primaryID, let index = sources.firstIndex(where: { $0.id == sourceID }) else { return nil }
        let position = index - (sources.first?.id == RecordingSource.primaryID ? 1 : 0)
        let palette = RecordingDesign.sourceColors
        return palette[max(sources[index].colorIndex ?? position, 0) % palette.count]
    }

    static func name(_ sourceID: UUID, in project: RecorderProject) -> String {
        sourceID == RecordingSource.primaryID ? appLocalized("本项目录制") : (project.source(sourceID)?.name ?? "—")
    }
    static func color(_ sourceID: UUID, in project: RecorderProject) -> Color? {
        color(sourceID, among: project.additionalSources)
    }
    static func segmentName(_ segment: ResolvedRecordingSegment, in project: RecorderProject, segments: [ResolvedRecordingSegment]) -> String {
        let ordinal = (segments.prefix { $0.id != segment.id }.filter { $0.media == nil && $0.sourceID == segment.sourceID }.count) + 1
        return String(format: appLocalized("%@ · 第 %ld 段"), name(segment.sourceID, in: project), ordinal)
    }
    static func url(_ source: RecordingSource) -> URL? {
        guard let package = ProjectFiles.package else { return source.media.screen.relativePath.hasPrefix("/") ? URL(fileURLWithPath: source.media.screen.relativePath) : nil }
        return ProjectStore.resolveMediaPath(source.media.screen.relativePath, session: RecordingSession(packageURL: package))
    }
}

struct RecordingSourceLibraryCard: View {
    let source: RecordingSource
    var excerpt: EditorMediaExcerpt? = nil
    let name: String
    let color: Color?
    var knownDuration: TimeInterval? = nil
    var selected = false
    /// Mirrors the bin's focus so an unfocused selection stops wearing the accent.
    var isFocused = true
    var select: () -> Void = {}
    var favorite = false
    var toggleFavorite: () -> Void = {}
    var tileWidth: CGFloat = 110
    var showsList = false
    var isRenaming = false
    var finishRename: (String?) -> Void = { _ in }
    let insert: () -> Void
    @State private var duration = 0.0
    @State private var isHovered = false
    private var url: URL? { RecordingSourcePresentation.url(source) }
    /// The same set every media card shows: place it, keep it.
    private var actions: [EditorMediaCardActions.Item] {
        var items: [EditorMediaCardActions.Item] = []
        if showsList && isHovered { items.append(.init(id: "insert", symbol: .plus, help: "插入到主轨", action: insert)) }
        if isHovered || favorite {
            items.append(.init(id: "favorite", symbol: favorite ? .starFilled : .star,
                               help: favorite ? "取消收藏" : "收藏，所有项目都能在素材库里找到它",
                               selected: favorite, action: toggleFavorite))
        }
        return items
    }
    private var displayDuration: String {
        if let range = excerpt?.range { return EditorView.transportTimestamp(range.upperBound - range.lowerBound) }
        return EditorMediaTimeBadge.duration(knownDuration ?? duration)
    }

    private var gridCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            EditorMediaThumbnail(selected: selected && excerpt?.range == nil && !isHovered, isFocused: isFocused, hovered: isHovered) {
                RecordingSourceThumbnail(url: url)
                    .modifier(EditorMediaSkim(source: isRenaming ? nil : excerpt, hovered: isHovered,
                                              showsDuration: true, loadsFileDuration: false, width: tileWidth))
                    .overlay(alignment: .topTrailing) {
                        EditorMediaCardActions(items: actions, tileWidth: tileWidth)
                    }
            }
            HStack(spacing: 5) {
                if let color { RoundedRectangle(cornerRadius: 3).fill(color).frame(width: 8, height: 8) }
                if isRenaming {
                    nameField
                } else {
                    Text(name).font(.appUI(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(isHovered ? EditorTheme.primaryText : EditorTheme.bodyText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    MediaInsertButton(hovered: isHovered, label: "插入到主轨", action: insert)
                }
            }.foregroundStyle(EditorTheme.bodyText)
        }
    }

    private var listRow: some View {
        HStack(spacing: 8) {
            RecordingSourceThumbnail(url: url)
                .frame(width: 52, height: 32)
                .modifier(EditorMediaSkim(source: isRenaming ? nil : excerpt, hovered: isHovered, magnifies: false, loadsFileDuration: false, width: 52))
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    if let color { RoundedRectangle(cornerRadius: 3).fill(color).frame(width: 8, height: 8) }
                    if isRenaming {
                        nameField
                    } else {
                        Text(name).font(.appUI(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    }
                }.foregroundStyle(EditorTheme.primaryText)
                HStack(spacing: 4) {
                    Text(appLocalized("录制"))
                    Text(displayDuration).monospacedDigit()
                }.font(.appUI(size: 11)).foregroundStyle(EditorTheme.secondaryText)
            }
            Spacer(minLength: 4)
            if (isHovered || favorite) && !isRenaming { EditorMediaCardActions(items: actions) }
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(selected ? EditorTheme.selectionWash : isHovered ? EditorTheme.chrome(0.04) : .clear))
    }

    private var nameField: some View {
        EditorInlineNameField(id: source.id, name: name, label: "录制名称", finish: finishRename)
            .layoutPriority(1)
    }

    @ViewBuilder private var card: some View { if showsList { listRow } else { gridCard } }

    var body: some View {
        Group {
            if isRenaming {
                card
            } else {
                card
                    .contentShape(MediaCardHitRegion(video: !showsList && excerpt != nil))
                    .onTapGesture(perform: select)
                    .onDrag { EditorMediaDrag.provider(for: .recording(source.id, excerpt?.range)) }
                    .help(name)
                    .accessibilityElement(children: .combine)
                    .accessibilityAction(named: Text(appLocalized("插入到主轨")), insert)
            }
        }
        .onHover { inside in
            withAnimation(SpringMotion.fade) { isHovered = inside }
        }
        .task(id: url) {
            if let knownDuration { excerpt?.loadDuration(knownDuration); return }
            guard let url else { return }
            if let track = try? await TimelinePreviewCompositionLoader.loadTrack(at: url, mediaType: .video, role: "录制") {
                duration = track.timeRange.duration.seconds
                excerpt?.loadDuration(duration)
            }
        }
    }
}

extension EditorStore {
    func renameRecordingSource(_ sourceID: UUID, to draft: String?) {
        guard let name = draft?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
              sourceID != RecordingSource.primaryID,
              let index = project.additionalSources.firstIndex(where: { $0.id == sourceID }),
              project.additionalSources[index].name != name else { return }
        var updated = project
        updated.additionalSources[index].name = name
        do { try replaceProject(with: updated, actionName: "重命名录制") }
        catch { reportError?(appErrorDescription(error)) }
    }

    func mediaRemovalDialog(assets: Set<UUID>, recordings: Set<UUID>) -> AppDialog? {
        let usage = recordings.subtracting([RecordingSource.primaryID]).reduce(0) {
            $0 + RecordingSourceEditing.usageCount($1, in: project.timeline)
        }
        let used = assets.isEmpty ? 0 : project.timeline.usedBinAssetIDs().intersection(assets).count
        guard usage > 0 || used > 0 else { return nil }
        if usage > 0 {
            return AppDialog(
                title: String(format: appLocalized("有 %ld 段录制在时间线上，确认移除？"), usage),
                message: used > 0 ? "录制和对应片段会一起移除。其他素材只从素材箱移除，时间线上的片段会保留。⌘Z 可撤销。"
                    : "录制及其时间线片段会一起移除，⌘Z 可撤销。", symbol: "trash",
                actions: [.init(id: "cancel", title: "取消", role: .cancel),
                          .init(id: "remove", title: "一起删除", role: .destructive)])
        }
        return AppDialog(
            title: String(format: appLocalized("时间线正在使用其中 %ld 项素材"), used),
            message: "只从素材箱移除，时间线上的片段和原文件都会保留。⌘Z 可撤销。", symbol: "film",
            actions: [.init(id: "cancel", title: "取消", role: .cancel),
                      .init(id: "remove", title: "仅从素材箱移除", role: .primary)])
    }

    /// One bin selection produces one confirmation and one undoable edit.
    func removeProjectMedia(assets: Set<UUID> = [], recordings: Set<UUID>, completion: @escaping () -> Void = {}) {
        let ids = recordings.subtracting([RecordingSource.primaryID])
        guard !isRemovingProjectMedia, !ids.isEmpty || !assets.isEmpty else { return }
        isRemovingProjectMedia = true
        Task { @MainActor in
            defer { isRemovingProjectMedia = false }
            if let dialog = mediaRemovalDialog(assets: assets, recordings: ids) {
                let answer = await AppDialogPresenter.response(to: dialog)
                guard answer.actionID == "remove" else { return }
            }
            if ids.isEmpty {
                do {
                    var next = project.timeline
                    next.mediaAssets.removeAll { assets.contains($0.id) }
                    try replaceTimeline(with: next, actionName: "移除素材")
                    completion()
                } catch { reportError?(appErrorDescription(error)) }
                return
            }
            do {
                var updated = project
                let durations = recordingDurations()
                for source in project.additionalSources where ids.contains(source.id) {
                    updated = try RecordingSourceEditing.removing(source.id, from: updated, sourceDurations: durations)
                }
                updated.timeline.mediaAssets.removeAll { assets.contains($0.id) }
                try replaceProject(with: updated, actionName: "从项目移除录制")
                selection = .screen
                completion()
            } catch { reportError?(appErrorDescription(error)) }
        }
    }
}

extension EditorView {
    /// `sourceRange` is the span of the recording to insert, as marked in the
    /// monitor; nil inserts the whole recording.
    func insertRecordingSource(_ sourceID: UUID, at requestedTime: TimeInterval?,
                               sourceRange: ClosedRange<TimeInterval>? = nil) {
        playbackController.pause()
        let time = requestedTime ?? playbackController.outputTime
        Task { @MainActor in
            do {
                guard let source = editorStore.project.source(sourceID), let url = RecordingSourcePresentation.url(source) else {
                    throw RecordingImportError.missingRecording
                }
                let generation = editorStore.recordingImportGeneration
                let track = try await TimelinePreviewCompositionLoader.loadTrack(at: url, mediaType: .video, role: "录制")
                guard generation == editorStore.recordingImportGeneration, editorStore.project.source(sourceID) == source else {
                    throw RecordingImportError.changed
                }
                var durations = mediaSession.sourceDurations
                durations[sourceID] = track.timeRange.duration.seconds
                let replacement = try RecordingSourceEditing.insertingFullRecording(sourceID, into: editorStore.project,
                    atOutputTime: time, sourceDurations: durations, sourceRange: sourceRange)
                try editorStore.replaceProject(with: replacement, actionName: "插入录制")
            } catch { hostActions.reportError(appErrorDescription(error)) }
        }
    }
}
