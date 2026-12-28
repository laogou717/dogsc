import AppKit
import RecorderCore
import SwiftUI

struct EditorExportPreferencesButton: View {
    let context: EditorSessionContext
    let store: EditorStore
    let media: EditorMediaSession
    let playback: EditorPlaybackController
    let session: EditorExportPreferenceSession
    let suppressHint: Bool
    var compact = false

    private var preparation: EditorExportPreparation { context.exporter.preparation }

    private func open() {
        ExportPreferencesIntroduction.markSeen()
        session.present(store: store)
    }

    var body: some View {
        let presented = Binding(
            get: { session.isPresented },
            set: { if $0 { open() } else { session.cancel() } }
        )
        Button(action: open) {
            ExportPreferenceIndicator(preparation: preparation, selected: session.isPresented, compact: compact)
        }
        .buttonStyle(EditorToolbarPressButtonStyle())
        .disabled(preparation.exporting)
        .editorPopoverKeyboardEntry(action: open)
        .accessibilityLabel(appLocalized("导出偏好"))
        .accessibilityIdentifier(ExportPreferencesIntroduction.target)
        .firstUseTourTarget(ExportPreferencesIntroduction.target, in: .editor, highlight: .rounded(8))
        .editorPopover(isPresented: presented, arrowEdge: .top, companion: session.companion,
                       animatesEntrance: true) {
            if let draft = session.draft {
                EditorExportPreferencesPanel(context: context, store: store, media: media,
                    playback: playback, draft: draft, session: session)
            }
        }
        .overlay(alignment: .topTrailing) {
            ExportPreferencesHint(media: media, playback: playback, store: store,
                suppressed: suppressHint || session.isPresented || preparation.exporting, open: open)
        }
        .modifier(ExportPreferenceHelp(preparation: preparation, store: store))
    }
}

/// Observe the small, changing values here, not at the popover anchor or
/// editor level. In particular, progress must not recreate a user's draft.
private struct ExportPreferenceHelp: ViewModifier {
    let preparation: EditorExportPreparation
    let store: EditorStore
    @AppStorage(EditorExportPreparation.preferenceKey) private var enabled = true

    func body(content: Content) -> some View {
        let state = preparation.status(enabled: enabled)
        let details = store.project.exportSettings.preferenceDescription
        content.help(appLocalized("导出偏好") + " · " + state + "\n" + details)
            .accessibilityValue(state + " · " + details)
    }
}

/// Shared visual measure for movie preparation and app downloads.
struct EditorProgressRing: View {
    let fraction: Double

    var body: some View {
        ZStack {
            Circle().strokeBorder(EditorTheme.chrome(0.14), lineWidth: 1.65)
            Circle().inset(by: 0.825)
                .trim(from: 0, to: fraction)
                .stroke(EditorTheme.accent, style: StrokeStyle(lineWidth: 1.65, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(SpringMotion.progress, value: fraction)
        }.frame(width: 18, height: 18)
    }
}

private struct ExportPreferenceIndicator: View {
    let preparation: EditorExportPreparation
    let selected: Bool
    let compact: Bool
    @AppStorage(EditorExportPreparation.preferenceKey) private var enabled = true

    var body: some View {
        let fraction = enabled ? preparation.displayedFraction : 0
        let ready = enabled && preparation.coverage?.movieReady == true
        // Keep the width stable while background frames arrive. Render the
        // fraction separately so the rest of the toolbar never relays out.
        let paused = enabled && !ready && preparation.fraction < 1 &&
            (preparation.waitingForResources || preparation.waitingForSpace || preparation.limitReached)
        return HStack(spacing: 6) {
            ZStack {
                EditorProgressRing(fraction: fraction)
                if ready { AppLineIcon(kind: .check, size: 12).foregroundStyle(EditorTheme.focus) }
                else if !enabled { AppLineIcon(kind: .lightningOff, size: 12.5) }
                else if paused { AppLineIcon(kind: .pause, size: 11) }
                else if fraction == 0 { AppLineIcon(kind: .lightning, size: 12.5) }
            }
            .frame(width: 18, height: 18)
            .animation(SpringMotion.fade, value: ready)
            .accessibilityHidden(true)
            if !compact {
                Text(preparation.summary(enabled: enabled))
                    .font(.appUI(size: 12.5, weight: .medium))
                    .monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.86)
                    .frame(width: 70, alignment: .leading)
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(selected ? EditorTheme.focus : EditorTheme.bodyText)
        .padding(.horizontal, compact ? 7 : 6).frame(height: 32)
        .background(selected ? EditorTheme.selectionWash : .clear,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .contentShape(Rectangle())
    }
}

extension PreparedVideoCoverage {
    var displayPercentage: String {
        count > 0 && percent == 0 ? appLocalized("不到 1%") : "\(percent)%"
    }
    // In-flight frames are visible in the ring and strip, but do not
    // represent a saved section. Reserve 100% for closed, reusable files.
    func livePercent(rendering: Int) -> Int {
        guard total > 0, count < total else { return percent }
        return min(99, 100 * (count + rendering) / total)
    }
}

extension EditorExportPreparation {
    func summary(enabled: Bool) -> String {
        if exporting { return appLocalized("正在导出") }
        if !enabled || defersBeauty { return appLocalized("导出偏好") }
        if coverage?.movieReady == true { return appLocalized("成片就绪") }
        if waitingForSpace || limitReached {
            if coverage?.percent == 100 { return appLocalized("画面就绪") }
            return appLocalized(limitReached ? "缓存达上限" : "磁盘空间不足")
        }
        if unavailable { return appLocalized("导出偏好") }
        if coverage == nil, displayedCoverage != nil { return appLocalized("检查缓存") }
        if coverage?.percent == 100 {
            return appLocalized(running && pause == nil && !preparingDuringPlayback ? "合成中" : "画面就绪")
        }
        if let coverage, coverage.total > 0, coverage.count + renderingFrames > 0 {
            if finishedPartially && !running {
                return String(format: appLocalized("已准备 %@"), coverage.displayPercentage)
            }
            let percent = coverage.livePercent(rendering: renderingFrames)
            return percent > 0 ? String(format: appLocalized("准备 %d%%"), percent) : appLocalized("准备 <1%")
        }
        // Merely reopening a project looks for reusable sections, but never
        // starts a writer. Don't imply that it is stuck at zero.
        if waitingForResources { return appLocalized("已暂停") }
        return appLocalized(running && pause == nil ? "准备中" : "导出偏好")
    }

    func status(enabled: Bool) -> String {
        guard enabled else { return appLocalized("已关闭，保留已有缓存") }
        if exporting { return appLocalized("正在导出") }
        if defersBeauty { return appLocalized("美颜已开启，导出时渲染") }
        if coverage == nil, let displayedCoverage {
            return appLocalized("正在检查缓存…") + " · " + displayedCoverage.displayPercentage
        }
        if coverage?.movieReady == true { return appLocalized("成片已就绪") }
        if waitingForSpace || limitReached {
            if coverage?.percent == 100 { return appLocalized("画面已就绪，导出时合成音视频") }
            let state = appLocalized(limitReached ? "已达缓存上限，可调高" : "磁盘空间不足，已暂停")
            guard let coverage, fraction > 0 else { return state }
            return state + " · " + coverage.displayPercentage
        }
        if unavailable { return appLocalized("本次按常规导出") }
        if coverage?.percent == 100 {
            return running && pause == nil && !preparingDuringPlayback
                ? appLocalized("正在准备成片") : appLocalized("已准备 100% 的画面")
        }
        if running, pause == nil, let coverage, renderingFrames > 0 {
            return String(format: appLocalized("渲染中 · %d / %d 帧"),
                          min(coverage.total, coverage.count + renderingFrames), coverage.total)
        }
        let progress = coverage.map { value in
            if renderingFrames > 0 {
                let percent = value.livePercent(rendering: renderingFrames)
                return percent > 0 ? String(format: appLocalized("准备 %d%%"), percent) : appLocalized("准备 <1%")
            }
            return String(format: appLocalized("已准备 %@"), value.displayPercentage)
        }
        let state: String
        switch pause {
        case .recording: state = appLocalized("录制结束后继续")
        case .memory: state = appLocalized("等待释放内存")
        case .battery: state = appLocalized("接通电源后继续")
        case .lowPower: state = appLocalized("低电量模式下暂停")
        case .temperature: state = appLocalized("等待设备降温")
        case .unknownPower: state = appLocalized("等待电源状态")
        case .preview: state = appLocalized("预览优先")
        case .interaction: state = appLocalized("等待空闲")
        case nil:
            if finishedPartially && !running, let coverage {
                return String(format: appLocalized("已准备 %@，其余画面将在导出时渲染"), coverage.displayPercentage)
            }
            state = appLocalized(running ? "正在准备画面" : "等待空闲")
        }
        guard let progress, displayedFraction > 0 else { return state }
        return state + " · " + progress
    }
}

/// A short, nonmodal upgrade hint. Never raise a window over a live preview,
/// steal focus, or restart an onboarding tour the user already completed.
private struct ExportPreferencesHint: View {
    let media: EditorMediaSession
    let playback: EditorPlaybackController
    let store: EditorStore
    let suppressed: Bool
    let open: () -> Void
    @Environment(\.editorIsActive) private var active
    @State private var visible = false

    private var eligible: Bool {
        guard !suppressed, active, case .ready = media.lifecycle else { return false }
        return !playback.isPlaying && !playback.scrubIsActive && store.interaction == nil
    }

    var body: some View {
        ExportPreferencesTip(visible: visible && eligible, open: open, dismiss: { visible = false })
            .task(id: eligible) {
                visible = false
                guard eligible, ExportPreferencesIntroduction.needsHint() else { return }
                do { try await Task.sleep(for: .milliseconds(950)) } catch { return }
                guard !Task.isCancelled, ExportPreferencesIntroduction.needsHint(),
                      NSApp.isActive, NSApp.modalWindow == nil,
                      !FirstUseTourController.controller(for: .editor).isPending else { return }
                visible = true
                ExportPreferencesIntroduction.markSeen()
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                visible = false
            }
    }
}

struct ExportPreferencesTip: View {
    let visible: Bool
    let open: () -> Void
    let dismiss: () -> Void

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .overlay(alignment: .topTrailing) {
                if visible {
                    hint
                        .offset(x: 12, y: 42)
                        .transition(SpringMotion.reducesMotion ? .opacity :
                            .opacity.combined(with: .scale(scale: 0.975, anchor: .topTrailing)))
                }
            }
            .animation(SpringMotion.panel, value: visible)
    }

    private var hint: some View {
        HStack(alignment: .top, spacing: 9) {
            Button {
                dismiss()
                open()
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(appLocalized("提前准备导出"))
                        .font(.appUI(size: 13, weight: .semibold))
                        .foregroundStyle(EditorTheme.primaryText)
                    Text(appLocalized("点这里管理后台预渲染，也能记住常用的画质和编码。"))
                        .font(.appUI(size: 12)).foregroundStyle(EditorTheme.secondaryText)
                        .multilineTextAlignment(.leading).lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(width: 211, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("editor.export.preferences.tip")
            Button(action: dismiss) { AppLineIcon(kind: .close, size: 12) }
                .buttonStyle(.editorDismissIcon(size: 20))
                .accessibilityLabel(appLocalized("关闭提示"))
        }
        .padding(.leading, 14).padding(.trailing, 9).padding(.vertical, 12)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(EditorTheme.panelRaised)
                .overlay(alignment: .topTrailing) {
                    RoundedRectangle(cornerRadius: 2).fill(EditorTheme.panelRaised)
                        .frame(width: 12, height: 12).rotationEffect(.degrees(45))
                        .offset(x: -22, y: -5)
                }
                .compositingGroup()
                .shadow(color: Color.black.opacity(0.15), radius: 12, y: 4)
                .shadow(color: Color.black.opacity(0.06), radius: 1)
        }
        .fixedSize()
    }
}

/// Only this label observes the publisher. Encoding, cancelling and finishing
/// need no invalidations of the timeline or top-level editor.
struct DeliveryActionLabel: View {
    @ObservedObject var exporter: VideoExporter

    private var background: Bool { exporter.delivery.continuedInBackground }

    private var icon: AppLineIcon.Kind {
        guard background else { return .arrowUpRight }
        if exporter.isExporting { return .export }
        if exporter.failure != nil { return .warning }
        return exporter.lastExportURL == nil ? .arrowUpRight : .check
    }

    private var label: String {
        if background {
            if exporter.isExporting {
                if exporter.status.stage == .cancelling { return appLocalized("取消中") }
                let percent = min(99, max(0, Int(exporter.exportProgress * 100)))
                return "\(percent)%"
            }
            if exporter.failure != nil { return appLocalized("导出失败") }
            if exporter.lastExportURL != nil { return appLocalized("已导出") }
        }
        return appLocalized("导出")
    }

    var body: some View {
        HStack(spacing: 6) {
            AppLineIcon(kind: icon, size: 15)
            Text(label).monospacedDigit().fixedSize().frame(minWidth: 29)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(background && exporter.isExporting ? appLocalized("导出进度") + " " + label : label)
    }
}
