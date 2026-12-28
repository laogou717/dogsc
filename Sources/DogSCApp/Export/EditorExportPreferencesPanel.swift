import RecorderCore
import SwiftUI

/// Compact rows for the export preferences popover. Both layouts keep
/// existing projects’ high frame rates selectable.
struct ExportVideoChoices: View {
    @Binding var resolution: CanvasResolution
    @Binding var rate: OutputFrameRate
    @Binding var codec: ExportVideoCodec
    @Binding var quality: ExportQuality
    let savedRate: OutputFrameRate

    /// Preserve the original rate in a draft. Only show legacy choices for
    /// documents already using them, never add them to a new project.
    static func rates(including saved: OutputFrameRate) -> [OutputFrameRate] {
        let choices = OutputFrameRate.exportProductChoices
        return choices.contains(saved) ? choices : choices + [saved]
    }

    var body: some View {
        VStack(spacing: 10) {
            row("分辨率", CanvasResolution.allCases, $resolution) {
                $0 == .source ? "原始" : $0.rawValue
            }
            row("帧率", Self.rates(including: savedRate), $rate) { "\($0.rawValue) fps" }
                .help(appLocalized(rate == .fps30 ? "更小" : "更流畅"))
            row("编码", ExportVideoCodec.allCases, $codec) { $0.displayName }
                .help(appLocalized(codec == .hevc ? "更省空间" : "兼容好"))
            row("画质", ExportQuality.allCases, $quality) { $0.displayName }
                .help(appLocalized(quality.detail))
        }
    }

    private func row<Value: Hashable>(_ title: String, _ options: [Value], _ value: Binding<Value>,
                                      _ label: @escaping (Value) -> String) -> some View {
        let english = AppLocalization.shared.locale.language.languageCode?.identifier == "en"
        return HStack(spacing: 5) {
            Text(appLocalized(title))
                .font(.appUI(size: 12.5, weight: .medium))
                .foregroundStyle(EditorTheme.primaryText)
                .frame(width: english ? 74 : 48, alignment: .leading)
            Spacer(minLength: 0)
            AppSegmentedChoice(options: options, selection: value, label: label,
                               optionMinWidth: nil, fillsWidth: true, compact: true)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(appLocalized(title))
        }
    }
}

struct EditorExportPreferencesPanel: View {
    let context: EditorSessionContext
    let store: EditorStore
    let media: EditorMediaSession
    let playback: EditorPlaybackController
    @Bindable var draft: EditorExportPreferenceSession.Draft
    let session: EditorExportPreferenceSession

    private var english: Bool { AppLocalization.shared.locale.language.languageCode?.identifier == "en" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            heading
            ExportPreferenceProgress(context: context, store: store, media: media,
                                      playback: playback, draft: draft)
                .padding(.top, 12).padding(.bottom, 13)
            divider
            ExportVideoChoices(resolution: $draft.settings.resolution, rate: $draft.settings.frameRate,
                               codec: $draft.codec, quality: $draft.settings.quality,
                               savedRate: draft.original.frameRate)
            .padding(.vertical, 15)
            divider
            actions.padding(.top, 13)
        }
        .font(.appUI(size: 13))
        .foregroundStyle(EditorTheme.primaryText)
        .padding(.horizontal, 17).padding(.vertical, 14)
        .frame(width: english ? 396 : 354)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("editor.export.preferences.panel")
    }

    private var heading: some View {
        HStack(spacing: 5) {
            Text(appLocalized("导出偏好")).font(.appUI(size: 16, weight: .semibold))
            Spacer(minLength: 4)
            Button {
                withAnimation(SpringMotion.panel) { draft.useDefault() }
            } label: {
                HStack(spacing: 4) {
                    AppLineIcon(kind: .refresh, size: 13)
                    Text(appLocalized("套用默认")).font(.appUI(size: 12, weight: .medium))
                }
                .foregroundStyle(EditorTheme.secondaryText)
                .padding(.horizontal, 7).frame(height: 26)
            }
            .buttonStyle(EditorToolbarPressButtonStyle())
            .disabled(draft.isDefault)
            .help(draft.baseline.preferenceDescription)
            .accessibilityIdentifier("editor.export.preferences.useDefault")
            Button { session.cancel() } label: { AppLineIcon(kind: .close, size: 13) }
                .buttonStyle(.editorDismissIcon(size: 24))
                .accessibilityLabel(appLocalized("关闭导出偏好"))
                .padding(.trailing, -5)
        }
    }

    private var divider: some View { Rectangle().fill(EditorTheme.hairline).frame(height: 1) }

    private var actions: some View {
        HStack(spacing: 10) {
            if draft.isDefault {
                HStack(spacing: 6) {
                    AppLineIcon(kind: .check, size: 15)
                    Text(appLocalized("已是新项目默认"))
                }
                .foregroundStyle(EditorTheme.secondaryText)
            } else if draft.canRemember {
                EditorToggle(isOn: $draft.remember, title: "设为新项目默认")
                    .fixedSize(horizontal: true, vertical: false)
                    .help(appLocalized("仅用于以后新录制的项目，其他已有项目保持原设置。"))
                    .accessibilityIdentifier("editor.export.preferences.remember")
            } else {
                Text(appLocalized("旧版帧率仅用于本项目")).foregroundStyle(EditorTheme.secondaryText)
            }
            Spacer(minLength: 0)
            Button { session.apply(to: store) } label: {
                Text(appLocalized(draft.changed ? "应用" : "完成"))
                    .font(.appUI(size: 12.5, weight: .semibold))
                    .frame(minWidth: 68, minHeight: 30)
                    .foregroundStyle(EditorTheme.onAccentFill)
                    .background(EditorTheme.accent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 7))
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("editor.export.preferences.apply")
        }
        .font(.appUI(size: 12.5))
    }
}

private struct ExportPreferenceProgress: View {
    let context: EditorSessionContext
    let store: EditorStore
    let media: EditorMediaSession
    let playback: EditorPlaybackController
    let draft: EditorExportPreferenceSession.Draft
    @AppStorage(EditorExportPreparation.preferenceKey) private var enabled = true
    @State private var preview: Preview?

    private struct Query: Equatable {
        let settings: ExportSettings
        let revision: UInt64
        let media: EditorMediaSessionLifecycle
        let timing: UInt64
        let package: URL?
    }
    private struct Preview {
        let query: Query
        let result: PreparedVideoCoverage?
    }

    private var preparation: EditorExportPreparation { context.exporter.preparation }

    private var query: Query? {
        guard enabled, !preparation.defersBeauty, draft.original != draft.settings,
              media.prepared?.request.packageURL == context.projectIdentity.packageURL else { return nil }
        return Query(settings: draft.settings, revision: store.exportRevision, media: media.lifecycle,
                     timing: media.cameraTimingRevision, package: context.projectIdentity.packageURL)
    }

    private func description(for query: Query?) -> String {
        guard enabled, !preparation.defersBeauty else { return preparation.status(enabled: enabled) }
        if let prepared = media.prepared, prepared.outputDuration < 10 {
            return appLocalized("不足 10 秒，按常规导出")
        }
        guard let query else { return preparation.status(enabled: true) }
        guard let preview, preview.query == query else { return appLocalized("正在检查缓存…") }
        guard let result = preview.result else { return appLocalized("本次按常规导出") }
        guard result.count > 0 else { return appLocalized("这组参数暂无缓存") }
        if result.movieReady { return appLocalized("应用后可直接保存成片") }
        return String(format: appLocalized("应用后可复用 %@"), result.displayPercentage)
    }

    var body: some View {
        let lookup = query
        let coverage = lookup == nil ? preparation.displayedCoverage : (preview?.query == lookup ? preview?.result : nil)
        let status = description(for: lookup)
        let storagePaused = enabled && !draft.changed && !preparation.defersBeauty &&
            coverage?.movieReady != true && (preparation.waitingForSpace || preparation.limitReached)
        VStack(alignment: .leading, spacing: 10) {
            ExportPreferenceFilmstrip(media: media, playback: playback, store: store, coverage: enabled ? coverage : nil,
                                      rendering: enabled && lookup == nil ? preparation.renderingRange : nil)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(appLocalized("后台预渲染"))
                        .font(.appUI(size: 13, weight: .medium))
                    Text(status)
                        .font(.appUI(size: 11.5)).monospacedDigit()
                        .foregroundStyle(EditorTheme.secondaryText)
                        .lineLimit(1).minimumScaleFactor(0.85)
                        .frame(height: 16, alignment: .leading)
                        .contentTransition(.identity)
                        .help(status)
                        .accessibilityIdentifier("editor.export.preferences.status")
                }
                Spacer(minLength: 0)
                if storagePaused {
                    Button {
                        AppSettingsWindowController.shared.show(section: .editor, relativeTo: NSApp.mainWindow)
                    } label: {
                        Text(appLocalized("缓存设置")).font(.appUI(size: 11.5, weight: .medium))
                            .foregroundStyle(EditorTheme.accent)
                            .frame(minHeight: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("editor.export.preferences.cacheSettings")
                } else {
                    Text(appLocalized("所有项目共用"))
                        .font(.appUI(size: 11)).foregroundStyle(EditorTheme.tertiaryText)
                }
                EditorToggle(isOn: $enabled)
                    .accessibilityLabel(appLocalized("后台预渲染"))
                    .accessibilityIdentifier("editor.export.prepareWhenIdle")
            }
            .help(appLocalized("接通电源后，DogSC 会在编辑间隙和播放流畅时准备画面。拖动或录制时会暂停，导出时自动补齐剩余部分。"))
        }
        .task(id: lookup) {
            preview = nil
            guard let lookup else { return }
            do {
                // Coalesce rapid changes and stay out of the thumb animation.
                try await Task.sleep(for: .milliseconds(190))
                let result = try await preparation.lookup(context: context, store: store, media: media,
                                                          settings: lookup.settings)
                try Task.checkCancellation()
                if query == lookup { preview = Preview(query: lookup, result: result) }
            } catch {
                if !Task.isCancelled, query == lookup { preview = Preview(query: lookup, result: nil) }
            }
        }
    }
}

private struct ExportPreferenceFilmstrip: View {
    let media: EditorMediaSession
    let playback: EditorPlaybackController
    let store: EditorStore
    let coverage: PreparedVideoCoverage?
    let rendering: Range<Int>?
    @State private var frames: [Int: CGImage] = [:]
    private static let tiles = 6
    private struct Content: Equatable {
        let media: EditorMediaSessionLifecycle
        let revision: UInt64
    }
    private struct Sampling: Equatable {
        let content: Content
        let busy: Bool
    }

    var body: some View {
        let content = Content(media: media.lifecycle, revision: store.exportRevision)
        let sample = Sampling(content: content, busy: playback.isPlaying || playback.scrubIsActive)
        HStack(spacing: 0) {
            ForEach(0..<Self.tiles, id: \.self) { slot in
                Rectangle().fill(EditorTheme.chrome(slot.isMultiple(of: 2) ? 0.09 : 0.12))
                    .overlay {
                        if let frame = frames[slot] {
                            Image(decorative: frame, scale: 1)
                                .resizable().scaledToFill().transition(.opacity)
                        }
                    }
                    .clipped()
            }
        }
        .frame(height: 40)
        .overlay {
            // Only tint the unprepared spans. Sampling from left to right
            // would falsely mark a freshly edited hole as ready.
            Canvas { graphics, size in
                let bounds = CGRect(origin: .zero, size: size)
                var shade = Path(bounds)
                if let coverage, coverage.total > 0 {
                    let scale = size.width / CGFloat(coverage.total)
                    func boundsOf(_ span: Range<Int>) -> CGRect {
                        CGRect(x: CGFloat(span.lowerBound) * scale, y: 0,
                               width: CGFloat(span.count) * scale, height: size.height)
                    }
                    func bar(_ rect: CGRect) -> Path {
                        Path(CGRect(x: rect.minX, y: rect.maxY - 3, width: rect.width, height: 3))
                    }
                    for span in coverage.ranges {
                        let rect = boundsOf(span)
                        shade.addRect(rect)
                        graphics.fill(bar(rect), with: .color(EditorTheme.accent))
                    }
                    // Uncommitted frames are visible, but never in the saved
                    // ranges used by cache lookup, resume or delivery.
                    if let rendering {
                        let rect = boundsOf(rendering)
                        shade.addRect(rect)
                        graphics.fill(Path(rect), with: .color(EditorTheme.panelRaised.opacity(0.34)))
                        graphics.fill(bar(rect), with: .color(EditorTheme.accent.opacity(0.55)))
                    }
                }
                graphics.fill(shade, with: .color(EditorTheme.panelRaised.opacity(0.7)), style: .init(eoFill: true))
            }
            .id(coverage?.ranges)
            .transition(.opacity)
            .animation(SpringMotion.fade, value: coverage)
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
            .strokeBorder(EditorTheme.hairline, lineWidth: 0.5))
        .accessibilityHidden(true)
        .onChange(of: content, initial: true) { _, _ in
            frames = [:]
            guard case .ready = content.media, let prepared = media.prepared else { return }
            let step = prepared.outputDuration / Double(Self.tiles)
            for slot in 0..<Self.tiles {
                let time = (Double(slot) + 0.5) * step
                frames[slot] = media.cachedFilmstripImage(atOutputTime: time, tolerance: step * 0.4,
                                                         timeline: store.project.timeline)
            }
        }
        .task(id: sample, priority: .utility) {
            guard !sample.busy, case .ready = content.media, let prepared = media.prepared else { return }
            do { try await Task.sleep(for: .milliseconds(190)) } catch { return }
            let step = prepared.outputDuration / Double(Self.tiles)
            for slot in 0..<Self.tiles where frames[slot] == nil {
                guard !Task.isCancelled, !playback.isPlaying, !playback.scrubIsActive else { return }
                let time = (Double(slot) + 0.5) * step
                let image = await media.overviewThumbnail(atOutputTime: time, timeline: store.project.timeline)
                guard !Task.isCancelled else { return }
                withAnimation(SpringMotion.fade) { frames[slot] = image }
            }
        }
    }
}
