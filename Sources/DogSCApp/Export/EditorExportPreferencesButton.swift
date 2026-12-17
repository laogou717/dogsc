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
            ExportPreferenceIndicator(preparation: preparation, selected: session.isPresented)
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

private struct ExportPreferenceIndicator: View {
    let preparation: EditorExportPreparation
    let selected: Bool
    @AppStorage(EditorExportPreparation.preferenceKey) private var enabled = true

    var body: some View {
        let fraction = enabled ? (preparation.displayedCoverage?.fraction ?? 0) : 0
        let ready = enabled && preparation.coverage?.movieReady == true
        // A playback budget may change several times during one scene. Keep
        // the toolbar glyph stable while the progress ring tracks real hits.
        let paused = enabled && !ready && preparation.pause == .resources
        let symbol = ready ? "checkmark" : paused ? "pause.fill" : enabled ? "bolt.fill" : "bolt.slash"
        ZStack {
            Circle().strokeBorder(EditorTheme.chrome(0.12), lineWidth: 1.65)
            Circle()
                .inset(by: 0.825)
                .trim(from: 0, to: fraction)
                .stroke(EditorTheme.accent, style: StrokeStyle(lineWidth: 1.65, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(SpringMotion.progress, value: fraction)
            // Crossfade fixed glyphs. A content transition on a changing
            // system image can rasterize the toolbar on every animation tick.
            ZStack {
                Image(systemName: "bolt.fill").opacity(symbol == "bolt.fill" ? 1 : 0)
                Image(systemName: "pause.fill").opacity(symbol == "pause.fill" ? 1 : 0)
                Image(systemName: "bolt.slash")
                    .font(.system(size: 10.5, weight: .medium))
                    .opacity(!enabled ? 1 : 0)
                Image(systemName: "checkmark")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(EditorTheme.accent)
                    .opacity(ready ? 1 : 0)
            }
            .font(.system(size: 9.5, weight: .medium))
            .foregroundStyle(EditorTheme.secondaryText)
            .animation(SpringMotion.fade, value: symbol)
            .accessibilityHidden(true)
        }
        .frame(width: 19, height: 19)
        .frame(width: 32, height: 32)
        .background(selected ? EditorTheme.selectionWash : .clear,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .contentShape(Rectangle())
    }
}

extension PreparedVideoCoverage {
    var displayPercentage: String {
        count > 0 && percent == 0 ? appLocalized("不到 1%") : "\(percent)%"
    }
}

extension EditorExportPreparation {
    func status(enabled: Bool) -> String {
        guard enabled else { return appLocalized("已关闭，保留已有缓存") }
        if exporting { return appLocalized("正在导出") }
        if coverage == nil, let displayedCoverage {
            return appLocalized("正在检查缓存…") + " · " + displayedCoverage.displayPercentage
        }
        if waitingForSpace {
            let state = appLocalized("空间不足，已暂停预渲染")
            guard let coverage, fraction > 0 else { return state }
            return state + " · " + coverage.displayPercentage
        }
        if unavailable { return appLocalized("本次按常规导出") }
        if coverage?.movieReady == true { return appLocalized("成片已就绪") }
        if coverage?.percent == 100 {
            return running && pause == nil && !preparingDuringPlayback
                ? appLocalized("正在准备成片") : appLocalized("已准备 100% 的画面")
        }
        let progress = coverage.map { String(format: appLocalized("已准备 %@"), $0.displayPercentage) }
        let state: String
        switch pause {
        case .resources: state = appLocalized("等待系统空闲")
        case .preview: state = appLocalized("预览优先")
        case .interaction: state = appLocalized("等待空闲")
        case nil:
            if finishedPartially { return progress ?? appLocalized("本次按常规导出") }
            state = appLocalized(running ? "正在准备画面" : "等待空闲")
        }
        guard let progress, fraction > 0 else { return state }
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
