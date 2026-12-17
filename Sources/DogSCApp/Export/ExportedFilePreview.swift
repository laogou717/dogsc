import RecorderCore
import SwiftUI

/// A background export can finish after more edits. Play the published file
/// with its own clock, independent of the project and of the asset monitor.
struct ExportedFilePreview: View {
    let url: URL
    @ObservedObject var monitor: EditorAssetMonitor

    var body: some View {
        VStack(spacing: 6) {
            Color.black.aspectRatio(16.0 / 9.0, contentMode: .fit)
                .overlay {
                    if let item = monitor.previewing {
                        EditorAssetMonitorContent(previewing: item, playback: monitor.playback)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .contentShape(Rectangle())
                .onTapGesture { monitor.playback.toggle() }
                .accessibilityLabel(appLocalized("成片预览"))
            ExportedFileTransport(playback: monitor.playback)
        }
        .task(id: url) {
            let kind: MediaAssetKind = url.pathExtension.lowercased() == "m4a" ? .audio : .video
            monitor.preview(MediaAsset(path: url.path, kind: kind, name: url.lastPathComponent), at: url.path)
        }
        .onDisappear { monitor.returnToProgramme() }
    }
}

private struct ExportedFileTransport: View {
    @ObservedObject var playback: EditorAssetPreviewPlayback

    var body: some View {
        HStack(spacing: 8) {
            Button(action: playback.toggle) {
                AppLineIcon(kind: playback.isPlaying ? .pause : .play, size: 15)
                    .foregroundStyle(EditorTheme.panelRaised)
                    .frame(width: 28, height: 28)
                    .background(EditorTheme.primaryText, in: Circle())
            }
            .buttonStyle(EditorMonitorPlayButtonStyle())
            .keyboardShortcut(.space, modifiers: [])
            .accessibilityLabel(appLocalized(playback.isPlaying ? "暂停" : "播放"))
            .help(appLocalized(playback.isPlaying ? "暂停（空格）" : "播放（空格）"))
            .disabled(playback.loadError != nil || playback.duration <= 0)
            Text(ExportSheet.clockText(playback.time)).frame(minWidth: 47, alignment: .leading)
            EditorAssetPreviewProgress(playback: playback)
            Text(ExportSheet.clockText(playback.duration)).frame(minWidth: 47, alignment: .trailing)
        }
        .frame(height: 32).padding(.horizontal, 2)
        .font(.appUI(size: 12, weight: .medium)).monospacedDigit()
        .foregroundStyle(EditorTheme.secondaryText)
    }
}
