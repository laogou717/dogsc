import AVFoundation
import RecorderCore
import SwiftUI

/// A recent project can be opened for editing, or supply its original
/// recording to the current bin. Previewing never changes the active session.
struct EditorRecentProjects: View {
    let destination: URL?
    let store: EditorStore
    let open: (URL) -> Void
    let importRecording: (URL) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var projects: [RecentProjectSummary]?
    @State private var importing: URL?
    @State private var failure: String?
    @State private var imported = Set<URL>()

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text(appLocalized("最近项目")).font(.appUI(size: 19, weight: .semibold))
                Spacer()
                Button {
                    dismiss()
                    DispatchQueue.main.async { ProjectLibraryWindow.shared.show() }
                } label: {
                    Label(appLocalized("项目库"), systemImage: "square.grid.2x2")
                        .font(.appUI(size: 13, weight: .medium)).foregroundStyle(EditorTheme.focus)
                }.buttonStyle(.plain).disabled(importing != nil)
                Button { dismiss() } label: {
                    AppLineIcon(kind: .close, size: 14).frame(width: 29, height: 29)
                        .background(EditorTheme.chrome(0.05), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain).disabled(importing != nil)
                .keyboardShortcut(.cancelAction).accessibilityLabel(appLocalized("关闭"))
            }
            Divider()
            Group {
                if let projects {
                    if projects.isEmpty {
                        Text(appLocalized("暂无最近项目")).foregroundStyle(EditorTheme.secondaryText)
                    } else {
                        ScrollView {
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3),
                                      spacing: 14) {
                                ForEach(projects) { project in
                                    RecentProjectTile(summary: project, destination: destination, store: store,
                                        busy: importing == project.url, imported: imported.contains(project.url),
                                        open: { open(project.url) }, add: { importing = project.url })
                                        .disabled(importing != nil)
                                }
                            }.padding(.vertical, 2)
                        }
                    }
                } else { ProgressView().controlSize(.small) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            Text(failure ?? appLocalized("悬停预览原始录制。导入会将录制和标记复制到本项目素材中，不会改变时间线。"))
                .font(.appUI(size: 12))
                .foregroundStyle(failure == nil ? EditorTheme.secondaryText : EditorTheme.destructiveText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(21)
        .foregroundStyle(EditorTheme.primaryText)
        .frame(width: 696, height: 542)
        .background(EditorTheme.panelRaised)
        .interactiveDismissDisabled(importing != nil)
        .task {
            projects = await Task.detached(priority: .userInitiated) {
                ProjectStore.recentProjectSummaries(limit: 18)
            }.value
        }
        .task(id: importing) {
            guard let url = importing else { return }
            failure = nil
            defer { importing = nil }
            do {
                try await importRecording(url)
                imported.insert(url)
            } catch is CancellationError {
            } catch { failure = appErrorDescription(error) }
        }
    }
}

private struct RecentProjectTile: View {
    let summary: RecentProjectSummary
    let destination: URL?
    let store: EditorStore
    let busy: Bool
    let imported: Bool
    let open: () -> Void
    let add: () -> Void

    @State private var source: RecordingProjectImporter.RecentRecording?
    @State private var modified: Date?
    @State private var unavailable = false
    @State private var hovered = false
    @State private var player: AVPlayer?
    @Environment(\.accessibilityReduceMotion) private var reduce

    private var current: Bool { summary.url.standardizedFileURL == destination?.standardizedFileURL }
    private var inBin: Bool { imported || source?.existingID != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 7) {
                    preview
                    Text(verbatim: summary.displayTitle)
                        .font(.appUI(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(current)
            .help(current ? appLocalized("当前项目") : appLocalized("打开项目"))
            HStack(spacing: 4) {
                if let modified {
                    Text(modified, style: .relative).foregroundStyle(EditorTheme.secondaryText).lineLimit(1)
                }
                Spacer(minLength: 1)
                if current {
                    Text(appLocalized("当前项目")).foregroundStyle(EditorTheme.focus)
                } else if busy {
                    ProgressView().controlSize(.small)
                } else if inBin {
                    HStack(spacing: 3) {
                        AppLineIcon(kind: .check, size: 11)
                        Text(appLocalized("已导入"))
                    }.foregroundStyle(EditorTheme.focus)
                } else if unavailable {
                    Text(appLocalized("无可用录制")).foregroundStyle(EditorTheme.secondaryText)
                } else {
                    Button(action: add) {
                        HStack(spacing: 3) {
                            AppLineIcon(kind: .plus, size: 11)
                            Text(appLocalized("导入素材"))
                        }
                        .padding(.horizontal, 7).frame(height: 24)
                        .foregroundStyle(EditorTheme.focus)
                        .background(EditorTheme.selectionWash, in: RoundedRectangle(cornerRadius: 7))
                    }.buttonStyle(.plain).disabled(source == nil)
                }
            }.font(.appUI(size: 11.5, weight: .medium)).frame(height: 24)
        }
        .padding(9)
        .background(EditorTheme.chrome(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(current ? EditorTheme.focus : EditorTheme.hairline, lineWidth: 1)
        }
        .task(id: store.project.sources.map(\.id)) {
            guard let destination else { unavailable = true; return }
            let url = summary.url
            let project = store.project
            do {
                let result = try await RecordingProjectImporter.recentRecording(
                    at: url, in: project, destination: destination)
                try Task.checkCancellation()
                source = result
                unavailable = false
                modified = try? url.appendingPathComponent("project.json")
                    .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            } catch is CancellationError {
            } catch { unavailable = true }
        }
    }

    private var preview: some View {
        ZStack(alignment: .bottomTrailing) {
            RecordingSourceThumbnail(url: source?.url)
            if let player { EditorAssetPlayerLayer(player: player, overThumbnail: true).allowsHitTesting(false) }
            if let source {
                Text(RecordingSourcePresentation.duration(source.duration)).monospacedDigit()
                    .font(.appUI(size: 11, weight: .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 5)).padding(6)
            } else if unavailable {
                AppLineIcon(kind: .film, size: 23).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(height: 103)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onHover { hovered = $0 }
        .task(id: hovered && !busy && !reduce ? source?.url : nil) {
            player?.pause()
            player = nil
            guard hovered, !busy, !reduce, let source else { return }
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            let preview = AVPlayer(url: source.url)
            preview.isMuted = true
            player = preview
            preview.play()
        }
        .onDisappear { player?.pause(); player = nil }
    }
}
