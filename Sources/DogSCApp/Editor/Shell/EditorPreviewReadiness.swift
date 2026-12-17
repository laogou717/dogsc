import SwiftUI

/// Loading and error feedback has its own observation boundary. Neither
/// opening files nor an updated audio mix should invalidate the monitor.
struct EditorPreviewReadiness: View, Equatable {
    let mediaSession: EditorMediaSession
    let playbackController: EditorPlaybackController
    @State private var showsProgress = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.playbackController === rhs.playbackController && lhs.mediaSession === rhs.mediaSession
    }

    private enum Phase { case waiting, ready, failed }

    private var phase: Phase {
        switch (mediaSession.lifecycle, playbackController.lifecycle) {
        case (.failed, _), (_, .failed): .failed
        case (.ready, .ready): .ready
        default: .waiting
        }
    }

    var body: some View {
        let current = phase
        let visible = current == .failed || (current == .waiting && showsProgress)
        ZStack {
            if visible { previewPreparationStatus }
        }
        .allowsHitTesting(false)
        .animation(SpringMotion.fade, value: visible)
        .task(id: current) {
            showsProgress = false
            guard current == .waiting else { return }
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard !Task.isCancelled, phase == .waiting else { return }
            showsProgress = true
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
                showsProgress: false,
                isBlocking: true
            )
        case (.empty, _):
            previewStatusCard(
                title: "正在载入项目",
                detail: "",
                showsProgress: true,
                isBlocking: true
            )
        case (.preparing, _):
            previewStatusCard(
                title: mediaSession.prepared == nil ? "正在准备预览" : "正在更新预览",
                detail: "",
                showsProgress: true,
                isBlocking: mediaSession.prepared == nil
            )
        case (.failed, _):
            previewStatusCard(
                title: "预览准备失败",
                detail: mediaSession.errorMessage ?? "无法读取当前项目素材",
                showsProgress: false,
                isBlocking: true
            )
        case (.ready, .empty), (.ready, .preparing):
            previewStatusCard(
                title: !playbackController.hasPausedScreenFrame ? "正在准备预览" : "正在准备声音",
                detail: "",
                showsProgress: true,
                isBlocking: playbackController.endpoints == nil && !playbackController.hasPausedScreenFrame
            )
        }
    }

    func previewStatusCard(
        title: String,
        detail: String,
        showsProgress: Bool,
        isBlocking: Bool
    ) -> some View {
        return HStack(alignment: detail.isEmpty ? .center : .top, spacing: 10) {
            Group {
                if showsProgress {
                    ActivityRing()
                } else {
                    AppLineIcon(kind: .warning, size: 14).foregroundStyle(EditorTheme.bodyText)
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
}
