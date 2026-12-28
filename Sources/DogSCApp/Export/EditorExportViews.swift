import AppKit
import RecorderCore
import SwiftUI
import UniformTypeIdentifiers

struct EditorExportEstimate: Equatable, Sendable {
    let byteCount: Int64

    static func make(
        mediaPlan: ProjectTimelineMediaPlan,
        requestedDimensions: CanvasDimensions?,
        project: RecorderProject,
        outputKind: ExportOutputKind,
        includesAudio: Bool,
        outputRange: MediaTimeRange? = nil,
        videoCodecOverride: ExportVideoCodec? = nil
    ) -> EditorExportEstimate? {
        let outputDuration = outputRange?.duration ?? mediaPlan.outputDuration
        guard outputDuration.isFinite,
              outputDuration > 0 else { return nil }
        let totalBitsPerSecond: Int
        switch outputKind {
        case .audio:
            guard includesAudio else { return nil }
            totalBitsPerSecond = ExportEncodingPolicy.audioBitrate
        case .video:
            guard let requested = requestedDimensions else { return nil }
            var settings = project.exportSettings
            if let videoCodecOverride { settings.videoCodec = videoCodecOverride }
            let dimensions = settings.outputDimensions(for: requested)
            totalBitsPerSecond = ExportEncodingPolicy.videoBitrate(
                width: dimensions.width,
                height: dimensions.height,
                frameRate: settings.frameRate.rawValue,
                codec: settings.resolvedVideoCodec(for: requested),
                quality: settings.quality
            ) + (includesAudio ? ExportEncodingPolicy.audioBitrate : 0)
        }
        let byteCount = Double(totalBitsPerSecond)
            * outputDuration / 8
        guard byteCount.isFinite,
              byteCount >= 0,
              byteCount <= Double(Int64.max) else { return nil }
        return EditorExportEstimate(
            byteCount: Int64(byteCount)
        )
    }
}

/// Each editor owns its delivery snapshot. Results survive hiding the
/// sheet, even if the timeline was edited while writing the movie.
struct ExportSheetSession {
    var activeOutputURL: URL?
    var activeOutputKind: ExportOutputKind = .video
    var activeDuration: TimeInterval = 0
    var activeVideoCodec: ExportVideoCodec = .h264
    var activeDimensions: CanvasDimensions?
    var activeFrameRate: OutputFrameRate = .fps60
    var activeQuality: ExportQuality = .high
    var continuedInBackground = false
}

struct ExportSheet: View {
    let wallpaperURLResolver: EditorSessionContext.WallpaperURLResolver
    let projectAssetURLResolver: EditorSessionContext.ProjectAssetURLResolver
    let projectDisplayName: String
    let exportScope: EditorExportScope
    @ObservedObject var exporter: VideoExporter
    let editorStore: EditorStore
    let mediaSession: EditorMediaSession
    let playbackController: EditorPlaybackController
    @Environment(\.dismiss) private var dismiss
    @State private var requestFailure: ExportFailure?
    @State private var copiedDiagnostics = false
    @State private var selectedOutputURL: URL?
    @State private var customOutputBaseName: String?
    @State private var outputDirectoryURL: URL?
    @State private var isEditingOutputName = false
    @State private var outputNameDraft = ""
    @State private var outputNameAtEditingStart = ""
    @State private var outputNameError: String?
    @FocusState private var outputNameFocused: Bool
    @State private var selectedOutputKind: ExportOutputKind = .video
    @State private var showsSupportSheet = false
    @State private var didPrepareOutput = false
    /// A job finished while the sheet was closed; keep its result on reopen.
    @State private var showsBackgroundResult = false
    @State private var finishedURL: URL?
    @StateObject private var resultMonitor = EditorAssetMonitor()
    @State private var showsResolutionNotice = false

    init(
        wallpaperURLResolver: @escaping EditorSessionContext.WallpaperURLResolver,
        projectAssetURLResolver: @escaping EditorSessionContext.ProjectAssetURLResolver,
        projectDisplayName: String,
        exportScope: EditorExportScope = .fullProject,
        exporter: VideoExporter,
        editorStore: EditorStore,
        mediaSession: EditorMediaSession,
        playbackController: EditorPlaybackController
    ) {
        self.wallpaperURLResolver = wallpaperURLResolver
        self.projectAssetURLResolver = projectAssetURLResolver
        self.projectDisplayName = projectDisplayName
        self.exportScope = exportScope
        self.exporter = exporter
        self.editorStore = editorStore
        self.mediaSession = mediaSession
        self.playbackController = playbackController
    }

    // Preserve the preview width while making space for longer English labels.
    private var english: Bool { AppLocalization.shared.locale.language.languageCode?.identifier == "en" }
    private var optionsWidth: CGFloat { english ? 358 : 300 }

    private enum Phase { case options, running, done }

    private var phase: Phase {
        if exporter.isExporting { return .running }
        if completedExportURL != nil { return .done }
        return .options
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            HStack(alignment: .top, spacing: 22) {
                previewColumn
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                // The preview and footer keep the same geometry throughout a job.
                AppPageSwap(id: phase, from: phase == .options ? .leading : .trailing) {
                    switch phase {
                    case .options:
                        ScrollView {
                            optionsColumn
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                    case .running: runningColumn
                    case .done: doneColumn
                    }
                }
                .frame(width: optionsWidth, height: 420)
            }
            .padding(.horizontal, 22)
            .padding(.top, 16)
            .padding(.bottom, 6)
            footer
        }
        .frame(width: 460 + optionsWidth)
        .fixedSize(horizontal: false, vertical: true)
        .background(EditorTheme.panelSurface)
        .appControlFocusAppearance()
        .onExitCommand { closeSheet() }
        .onAppear {
            guard !didPrepareOutput else { return }
            didPrepareOutput = true
            if exporter.isExporting {
                selectedOutputKind = exporter.delivery.activeOutputKind
            } else if exporter.delivery.continuedInBackground, exporter.failure != nil {
                selectedOutputKind = exporter.delivery.activeOutputKind
            } else if exporter.delivery.continuedInBackground,
                      let url = exporter.lastExportURL,
                      url == exporter.delivery.activeOutputURL {
                showsBackgroundResult = true
                selectedOutputKind = exporter.delivery.activeOutputKind
            } else {
                exporter.resetResultForNewExportSelection()
            }
            exporter.delivery.continuedInBackground = false
            prepareSuggestedOutputURLIfNeeded()
        }
        .onDisappear {
            playbackController.endHoverPreview()
            resultMonitor.returnToProgramme()
            if exporter.isExporting || (finishedURL == nil && exporter.lastExportURL != nil) {
                exporter.delivery.continuedInBackground = true
            }
            if let finishedURL, exporter.lastExportURL == finishedURL, !exporter.isExporting {
                exporter.resetResultForNewExportSelection()
            }
        }
        .onChange(of: phase) { _, phase in
            if phase != .options { playbackController.endHoverPreview() }
            if phase != .done { resultMonitor.returnToProgramme() }
        }
        .onChange(of: selectedOutputURL) { _, _ in
            resetExportCompletionIfNeeded()
        }
        .onChange(of: editorStore.project.exportSettings) { _, _ in
            showsResolutionNotice = false
            resetExportCompletionIfNeeded()
        }
        .onChange(of: editorStore.project.exportSettings.frameRate) { _, _ in
            guard selectedOutputKind == .video,
                  customOutputBaseName == nil,
                  !exporter.isExporting else { return }
            refreshSuggestedOutputURL()
        }
        .onChange(of: selectedOutputKind) { _, _ in
            showsResolutionNotice = false
            guard !exporter.isExporting, !showsBackgroundResult else { return }
            if exporter.failure == nil || selectedOutputKind != exporter.delivery.activeOutputKind {
                exporter.resetResultForNewExportSelection()
            }
            refreshSuggestedOutputURL()
        }
        .onReceive(NotificationCenter.default.publisher(for: .appLanguageDidChange)) { _ in
            refreshAutomaticOutputNameIfNeeded()
        }
        .onChange(of: isEditingOutputName) { _, editing in
            if !editing { refreshAutomaticOutputNameIfNeeded() }
        }
        .sheet(isPresented: $showsSupportSheet) { AppSupportSheet() }
    }

    // MARK: - Header and footer

    private var header: some View {
        HStack(spacing: 10) {
            Text(appLocalized(exportScope.outputRange == nil || phase != .options ? "导出" : "导出选区"))
                .font(.appUI(size: 17, weight: .semibold))
                .foregroundStyle(EditorTheme.primaryText)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button { closeSheet() } label: { AppLineIcon(kind: .close, size: 16) }
                .buttonStyle(.editorDismissIcon(size: 28))
                .help(appLocalized(exporter.isExporting ? "关闭，导出在后台继续 (Esc)" : "关闭 (Esc)"))
                .accessibilityLabel(appLocalized("关闭导出面板"))
        }
        .padding(.leading, 22).padding(.trailing, 16).padding(.top, 16)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            switch phase {
            case .options:
                if let range = exportScope.outputRange {
                    rangeTag(range)
                }
                Spacer(minLength: 10)
                Button { dismiss() } label: { Text("取消") }
                    .buttonStyle(.appSheet(.ghost, large: true))
                Button { startExport() } label: {
                    HStack(spacing: 6) {
                        AppLineIcon(kind: .export, size: 16)
                        Text("导出")
                    }
                }
                .buttonStyle(.appSheet(.primary, large: true))
                .keyboardShortcut(.defaultAction)
                .disabled(!canStartExport)
                .help(disabledExportReason.map(appLocalized) ?? exportActionTitle)
                .accessibilityLabel(exportActionTitle)
            case .running:
                Spacer(minLength: 10)
                Button { exporter.cancelExport() } label: { Text("停止导出") }
                    .buttonStyle(.appSheet(.ghost, large: true))
                    .disabled(exporter.status.stage == .cancelling)
                Button { dismiss() } label: { Text("在后台继续") }
                    .buttonStyle(.appSheet(.normal, large: true))
                    .keyboardShortcut(.defaultAction)
                    .help(appLocalized("收起面板，导出在后台继续"))
            case .done:
                Spacer(minLength: 10)
                Button {
                    showsBackgroundResult = false
                    exporter.resetResultForNewExportSelection()
                    refreshSuggestedOutputURL()
                } label: {
                    HStack(spacing: 5) {
                        AppLineIcon(kind: .refresh, size: 14)
                        Text(appLocalized("重新设置"))
                    }
                }
                .buttonStyle(.appSheet(.normal, large: true))
                Button { finishAndClose() } label: {
                    HStack(spacing: 5) {
                        AppLineIcon(kind: .check, size: 15)
                        Text(appLocalized("完成"))
                    }
                }
                    .buttonStyle(.appSheet(.primary, large: true))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.leading, 22).padding(.trailing, 16).padding(.top, 14).padding(.bottom, 16)
        .overlay(alignment: .top) { Rectangle().fill(EditorTheme.chrome(0.075)).frame(height: 1) }
        .padding(.top, 10)
    }

    private func rangeTag(_ range: MediaTimeRange) -> some View {
        HStack(spacing: 8) {
            Text(appLocalized("选区")).fontWeight(.semibold)
            Text("\(rangeSegmentsText) · \(Self.clockText(range.duration))")
                .monospacedDigit()
            Spacer(minLength: 8)
            Text(appLocalized("只导出选中的主片段"))
        }
        .font(.appUI(size: 12.5))
        .foregroundStyle(EditorTheme.accent)
        .lineLimit(1)
        .padding(.horizontal, 10)
        .frame(height: 30)
        .frame(maxWidth: 420)
        .background(EditorTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(appLocalized("选区导出"))
        .accessibilityValue("\(rangeSegmentsText) · \(Self.clockText(range.duration))")
    }

    private var rangeSegmentsText: String {
        guard case let .timelineRange(_, first, ids) = exportScope else { return "" }
        return ids.count == 1
            ? String(format: appLocalized("第 %d 段"), first + 1)
            : String(format: appLocalized("第 %d–%d 段"), first + 1, first + ids.count)
    }

    // MARK: - Preview

    private var previewDuration: TimeInterval {
        if phase != .options, exporter.delivery.activeDuration > 0 { return exporter.delivery.activeDuration }
        return exportScope.outputRange?.duration ?? mediaSession.outputDuration
    }

    private var previewColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let url = completedExportURL {
                ExportedFilePreview(url: url, monitor: resultMonitor)
            } else {
                exportPreview
            }
            facts.padding(.top, 12).padding(.leading, 2)
            if phase == .options, let message = statusMessage {
                exportNotice(message.text, isError: message.isError)
                    .padding(.top, 16)
            } else if phase == .options, exportScope.outputRange == nil, selectedOutputKind == .video {
                ExportPreparationSummary(preparation: exporter.preparation)
                    .padding(.top, 16)
            }
        }
    }

    private var exportPreview: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let start = exportScope.outputRange?.start ?? 0
        let duration = max(exportScope.outputRange?.duration ?? mediaSession.outputDuration, 0)
        let restingFraction = duration > 0
            ? min(max((playbackController.outputTime - start) / duration, 0), 1) : 0
        let runningFraction: Double? = phase == .running
            ? min(max(exporter.exportProgress, 0), 1) : nil
        return ZStack {
            EditorCanvasRestingCover(showsNote: false)
            CanvasPreview(
                editorStore: editorStore, mediaSession: mediaSession,
                playbackController: playbackController, renderProject: editorStore.project,
                previewResolutionMode: .constant(.low), isCropping: false,
                showsEditingControls: false,
                cropDraft: .constant(editorStore.project.canvas.crop),
                wallpaperURLResolver: wallpaperURLResolver,
                projectAssetURLResolver: projectAssetURLResolver,
                onCanvasFocused: {}, onError: { text in
                    if requestFailure?.diagnostics == nil { requestFailure = ExportFailure(text) }
                }
            )
            .allowsHitTesting(false)
            if selectedOutputKind == .audio {
                Color.black.opacity(0.30)
                HStack(spacing: 7) {
                    AppLineIcon(kind: .waveform, size: 17)
                    Text("AAC · M4A").font(.appUI(size: 13, weight: .medium))
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                .foregroundStyle(.white).background(.black.opacity(0.62), in: Capsule())
                .allowsHitTesting(false)
            }
            ExportPreviewScrubOverlay(
                start: start,
                duration: duration,
                restingFraction: restingFraction,
                runningFraction: runningFraction,
                canHoverScrub: phase == .options,
                playbackController: playbackController
            )
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .clipShape(shape)
        .overlay(shape.strokeBorder(EditorTheme.chrome(0.075), lineWidth: 1))
        .contentShape(shape)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(appLocalized("成片预览"))
        .accessibilityHint(appLocalized("在预览上左右移动指针可以快速浏览全片"))
    }

    private var facts: some View {
        let isVideo = (phase == .options ? selectedOutputKind : exporter.delivery.activeOutputKind) == .video
        return HStack(alignment: .top, spacing: 14) {
            fact("时长", Self.clockText(previewDuration))
            if isVideo {
                resolutionFact(isVideo: true)
                fact("帧率", "\(outputFrameRate.rawValue)")
            }
            fact("编码", isVideo ? selectedVideoCodec.displayName : "AAC")
            fact("格式", isVideo ? "MP4" : "M4A")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(appLocalized("导出规格"))
        .accessibilityValue(outputConfigurationSummary)
    }

    private func fact(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(appLocalized(title))
                .font(.appUI(size: 12.5))
                .foregroundStyle(EditorTheme.tertiaryText)
            Text(value)
                .font(.appUI(size: 13.5, weight: .medium))
                .foregroundStyle(EditorTheme.primaryText)
                .monospacedDigit()
                .lineLimit(1)
        }
        .fixedSize()
    }

    private func resolutionFact(isVideo: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(appLocalized("分辨率"))
                .font(.appUI(size: 12.5)).foregroundStyle(EditorTheme.tertiaryText)
            HStack(spacing: 4) {
                Text(isVideo ? exportDimensionsText : "—")
                    .font(.appUI(size: 13.5, weight: .medium))
                    .foregroundStyle(EditorTheme.primaryText).monospacedDigit()
                if isVideo, let notice = resolutionAdjustmentNotice {
                    Button { showsResolutionNotice.toggle() } label: {
                        AppLineIcon(kind: .warning, size: 12)
                            .foregroundStyle(EditorTheme.accent)
                            .frame(width: 18, height: 18).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(notice)
                    .accessibilityLabel(appLocalized("导出尺寸已适配"))
                    .popover(isPresented: $showsResolutionNotice) {
                        Text(notice).font(.appUI(size: 13))
                            .foregroundStyle(EditorTheme.primaryText)
                            .padding(14).frame(width: 280, alignment: .leading)
                            .background(EditorTheme.panelSurface)
                    }
                }
            }
        }.fixedSize()
    }

    private var resolutionAdjustmentNotice: String? {
        guard phase == .options,
              let requested = requestedExportDimensions,
              let output = exportDimensions, output != requested else { return nil }
        return String(format: appLocalized("当前 H.264 编码器的长边上限为 4096 像素，导出已从 %@ 等比调整为 %@。选择 HEVC 可使用所选分辨率。"),
                      "\(requested.width) × \(requested.height)", "\(output.width) × \(output.height)")
    }

    private var outputFrameRate: OutputFrameRate {
        phase == .options ? editorStore.project.exportSettings.frameRate : exporter.delivery.activeFrameRate
    }

    private var selectedVideoCodec: ExportVideoCodec {
        if phase != .options { return exporter.delivery.activeVideoCodec }
        return editorStore.project.exportSettings.resolvedVideoCodec(
            for: requestedExportDimensions ?? CanvasDimensions(width: 1920, height: 1080)
        )
    }

    private var selectedQuality: ExportQuality {
        phase == .options ? editorStore.project.exportSettings.quality : exporter.delivery.activeQuality
    }

    private var exportDimensions: CanvasDimensions? {
        if phase != .options, let dimensions = exporter.delivery.activeDimensions { return dimensions }
        return requestedExportDimensions.map { editorStore.project.exportSettings.outputDimensions(for: $0) }
    }

    private var requestedExportDimensions: CanvasDimensions? {
        let source = mediaSession.canvasSourceSize(for: editorStore.project)
        guard source.width > 0, source.height > 0 else { return nil }
        return VideoExporter.requestedDimensions(for: editorStore.project,
            primary: mediaSession.prepared?.primarySourceDisplaySize ?? source, native: source)
    }

    private var exportDimensionsText: String {
        guard let dimensions = exportDimensions else { return appLocalized("准备中") }
        return "\(dimensions.width) × \(dimensions.height)"
    }

    private var outputConfigurationSummary: String {
        let time = Self.clockText(previewDuration)
        guard (phase == .options ? selectedOutputKind : exporter.delivery.activeOutputKind) == .video else { return "M4A · \(time)" }
        return "\(exportDimensionsText) · \(outputFrameRate.rawValue) fps · \(selectedVideoCodec.displayName) · \(appLocalized(selectedQuality.displayName)) · \(time) · MP4"
    }

    // MARK: - Options

    private var optionsColumn: some View {
        VStack(alignment: .leading, spacing: 16) {
            option("导出") {
                HStack(spacing: 8) {
                    outputKindCard(.video, title: "视频", detail: "画面和混音 · MP4", icon: .camera)
                    outputKindCard(.audio, title: "仅声音", detail: "剪辑后的混音 · M4A", icon: .waveform)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(appLocalized("导出格式"))
            outputDetails
                .appContentReveal(on: selectedOutputKind)
        }
    }

    private var outputDetails: some View {
        VStack(alignment: .leading, spacing: 16) {
            if selectedOutputKind == .video {
                option("分辨率") {
                    AppSegmentedChoice(
                        options: CanvasResolution.allCases,
                        selection: resolutionBinding,
                        label: { $0 == .source ? "原始" : $0.rawValue },
                        optionMinWidth: nil, fillsWidth: true
                    )
                }
                HStack(alignment: .top, spacing: 10) {
                    compactOption("帧率", note: outputFrameRate == .fps30 ? "更小" : "更流畅") {
                        AppSegmentedChoice(
                            options: ExportVideoChoices.rates(including: outputFrameRate),
                            selection: frameRateBinding,
                            label: { "\($0.rawValue)" },
                            optionMinWidth: nil, fillsWidth: true,
                            compact: !OutputFrameRate.exportProductChoices.contains(outputFrameRate)
                        )
                    }.frame(width: english ? 164 : 122)
                    compactOption("编码", note: selectedVideoCodec == .hevc ? "更省空间" : "兼容好") {
                        AppSegmentedChoice(
                            options: ExportVideoCodec.allCases,
                            selection: videoCodecBinding,
                            label: { $0.displayName },
                            optionMinWidth: nil, fillsWidth: true
                        )
                    }
                }
                option("画质", showsEstimate: true) {
                    AppSegmentedChoice(
                        options: ExportQuality.allCases,
                        selection: qualityBinding,
                        label: { $0.displayName },
                        optionMinWidth: nil, fillsWidth: true, compact: english
                    )
                    Text(appLocalized(selectedQuality.detail))
                        .font(.appUI(size: 11.5))
                        .foregroundStyle(EditorTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(appLocalized("将时间线上启用的声音混合为一个 M4A 文件。"))
                    .font(.appUI(size: 12.5))
                    .foregroundStyle(EditorTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            option("文件", showsEstimate: selectedOutputKind == .audio) {
                VStack(alignment: .leading, spacing: 6) {
                    fileNameField
                    placeRow
                }
            }
        }
    }

    private func compactOption<Content: View>(_ title: String, note: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(appLocalized(title)).font(.appUI(size: 12.5, weight: .medium))
                Spacer(minLength: 0)
                Text(appLocalized(note)).font(.appUI(size: 11.5))
                    .lineLimit(1).minimumScaleFactor(0.85)
            }
            .foregroundStyle(EditorTheme.secondaryText)
            content()
        }
    }

    private func option<Content: View>(_ title: String, showsEstimate: Bool = false,
                                       @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(appLocalized(title))
                    .font(.appUI(size: 12.5, weight: .medium))
                    .foregroundStyle(EditorTheme.secondaryText)
                    .accessibilityAddTraits(.isHeader)
                if showsEstimate, let estimate = outputEstimate {
                    Spacer(minLength: 0)
                    exportEstimate(estimate)
                }
            }
            content()
        }
    }

    private func exportEstimate(_ estimate: EditorExportEstimate) -> some View {
        let size = ByteCountFormatter.string(fromByteCount: estimate.byteCount, countStyle: .file)
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let percent = estimatedCodecSavingPercentage(for: estimate) {
                Text(String(format: appLocalized("预计省约 %d%%"), percent))
                    .font(.appUI(size: 11.5, weight: .medium))
                    .foregroundStyle(EditorTheme.secondaryText)
            }
            Text(String(format: appLocalized("约 %@"), size))
                .font(.appUI(size: 12.5, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(EditorTheme.primaryText)
                .contentTransition(.numericText(value: Double(estimate.byteCount)))
                .animation(SpringMotion.standard, value: estimate.byteCount)
                .accessibilityLabel(String(format: appLocalized("预计大小 · 约 %@"), size))
                .layoutPriority(1)
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("editor.export.estimate")
        .help(appLocalized("按当前画质、分辨率、编码和帧率估算，实际大小随内容变化"))
    }

    private func outputKindCard(_ kind: ExportOutputKind, title: String, detail: String, icon: AppLineIcon.Kind) -> some View {
        let selected = selectedOutputKind == kind
        let shape = RoundedRectangle(cornerRadius: EditorInterfaceRadius.card, style: .continuous)
        return Button {
            selectedOutputKind = kind
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    AppLineIcon(kind: icon, size: 13)
                    Text(appLocalized(title))
                }
                .font(.appUI(size: 13.5, weight: .medium))
                .foregroundStyle(selected ? EditorTheme.focus : EditorTheme.primaryText)
                Text(appLocalized(detail))
                    .font(.appUI(size: 11.5, weight: .medium))
                    .foregroundStyle(EditorTheme.secondaryText)
                    .lineLimit(1).minimumScaleFactor(0.85)
            }
            .padding(.horizontal, EditorInterfaceSpacing.tileInset).padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? EditorTheme.selectionWash : .clear, in: shape)
            .overlay(shape.strokeBorder(selected ? EditorTheme.accent : EditorTheme.hairline,
                                        lineWidth: selected ? 1.5 : 1))
            .contentShape(shape)
        }
        .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: EditorInterfaceRadius.card))
        .appButtonKeyboardFocus(in: shape)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .animation(SpringMotion.standard, value: selected)
    }

    private var fileNameField: some View {
        HStack(spacing: 0) {
            if isEditingOutputName {
                TextField("", text: $outputNameDraft)
                    .textFieldStyle(.plain)
                    .font(.appUI(size: 14))
                    .focused($outputNameFocused)
                    .onSubmit { _ = commitOutputNameEditing() }
                    .onExitCommand { cancelOutputNameEditing() }
                    .onChange(of: outputNameDraft) { _, _ in outputNameError = nil }
                    .onChange(of: outputNameFocused) { _, focused in
                        guard !focused, isEditingOutputName else { return }
                        if outputFileNameValidationError(outputNameDraft) == nil {
                            _ = commitOutputNameEditing()
                        } else {
                            cancelOutputNameEditing()
                        }
                    }
                    .accessibilityLabel(appLocalized("文件名"))
            } else {
                Text(selectedOutputURL?.deletingPathExtension().lastPathComponent ?? projectDisplayName)
                    .font(.appUI(size: 14))
                    .foregroundStyle(EditorTheme.primaryText)
                    .lineLimit(1).minimumScaleFactor(0.85).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .help(selectedOutputURL?.lastPathComponent ?? projectDisplayName)
                    .onTapGesture(count: 2) { beginOutputNameEditing() }
            }
            Text("." + selectedOutputKind.fileExtension)
                .font(.appUI(size: 14))
                .foregroundStyle(EditorTheme.tertiaryText)
                .padding(.horizontal, 4)
                .fixedSize()
            Button { isEditingOutputName ? (_ = commitOutputNameEditing()) : beginOutputNameEditing() } label: {
                AppLineIcon(kind: isEditingOutputName ? .check : .pencil, size: 13)
            }
            .buttonStyle(.editorDismissIcon(size: 28))
            .help(appLocalized(isEditingOutputName ? "完成改名" : "改名"))
            .accessibilityLabel(appLocalized(isEditingOutputName ? "完成改名" : "更改文件名"))
            .accessibilityValue(selectedOutputURL?.lastPathComponent ?? "")
        }
        .padding(.leading, 10).padding(.trailing, 4)
        .frame(height: 34)
        .background(EditorTheme.chrome(isEditingOutputName ? 0.08 : 0.045),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(alignment: .bottomLeading) {
            if let outputNameError {
                Text(appLocalized(outputNameError))
                    .font(.appUI(size: 11.5))
                    .foregroundStyle(EditorTheme.destructiveText)
                    .offset(y: 16)
            }
        }
        .disabled(exporter.isExporting)
    }

    private var placeRow: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let currentFolder = selectedOutputURL?.deletingLastPathComponent() ?? AppPreferences.exportDirectoryURL
        return HStack(spacing: 6) {
            Button { chooseOutputLocation() } label: {
                HStack(spacing: 8) {
                    AppLineIcon(kind: .folder, size: 13)
                    Text(selectedOutputFolderName ?? appLocalized("选择保存位置"))
                        .font(.appUI(size: 13))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(appLocalized("更改"))
                        .font(.appUI(size: 12))
                        .foregroundStyle(EditorTheme.tertiaryText)
                }
                .foregroundStyle(EditorTheme.secondaryText)
                .padding(.leading, 10).padding(.trailing, 8)
                .frame(height: 32)
                .overlay(shape.strokeBorder(EditorTheme.chrome(0.075), lineWidth: 1))
                .contentShape(shape)
            }
            .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 8))
            .disabled(exporter.isExporting)
            .help(selectedOutputDirectory ?? appLocalized("选择导出文件夹"))
            .accessibilityLabel(appLocalized("保存位置"))
            .accessibilityValue(selectedOutputDirectory ?? appLocalized("尚未选择"))

            Button {
                AppPreferences.openFolderInFinder(currentFolder)
            } label: {
                AppLineIcon(kind: .external, size: 13)
                    .foregroundStyle(EditorTheme.secondaryText)
                    .frame(width: 32, height: 32)
                    .overlay(shape.strokeBorder(EditorTheme.chrome(0.075), lineWidth: 1))
                    .contentShape(shape)
            }
            .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 8))
            .help(appLocalized("在访达中打开"))
            .accessibilityLabel(appLocalized("打开导出文件夹"))
        }
        .padding(.top, outputNameError == nil ? 0 : 14)
    }

    private var selectedOutputFolderName: String? {
        guard let folder = selectedOutputURL?.deletingLastPathComponent() else { return nil }
        return FileManager.default.displayName(atPath: folder.path)
    }

    /// Always visible below the preview. Long paths scroll inside the notice
    /// without moving the footer, hiding the first line or resizing the sheet.
    private func exportNotice(_ text: String, isError: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if isError {
                HStack(spacing: 6) {
                    AppLineIcon(kind: .warning, size: 14)
                        .foregroundStyle(EditorTheme.destructiveText)
                        .accessibilityHidden(true)
                    Text(appLocalized("导出遇到问题"))
                        .font(.appUI(size: 13, weight: .semibold))
                    Spacer(minLength: 4)
                    if let diagnostics = (exporter.failure ?? requestFailure)?.diagnostics {
                        Button(appLocalized(copiedDiagnostics ? "已复制" : "复制诊断")) {
                            NSPasteboard.general.clearContents()
                            copiedDiagnostics = NSPasteboard.general.setString(diagnostics, forType: .string)
                        }
                        .buttonStyle(.plain)
                        .font(.appUI(size: 12, weight: .medium))
                        .help(appLocalized("复制版本、导出设置和错误码，不包含文件名或路径"))
                    }
                }
            }
            let message = Text(text)
                .font(.appUI(size: 12))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            ViewThatFits(in: .vertical) {
                message
                ScrollView { message }
            }
            .frame(maxHeight: 66, alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .foregroundStyle(EditorTheme.primaryText)
        .background(EditorTheme.panelRaised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .id(text)
        .onAppear {
            copiedDiagnostics = false
            if isError { AccessibilityNotification.Announcement(text).post() }
        }
    }

    private var statusMessage: (text: String, isError: Bool)? {
        if let failure = exporter.failure ?? requestFailure { return (failure.message, true) }
        if mediaSession.prepared == nil, let message = mediaSession.errorMessage { return (message, true) }
        if let disabledExportReason { return (appLocalized(disabledExportReason), false) }
        return nil
    }

    // MARK: - Running and done

    private var runningColumn: some View {
        let progress = min(max(exporter.exportProgress, 0), 0.99)
        let percent = Int((progress * 100).rounded())
        let isAudio = exporter.delivery.activeOutputKind == .audio
        let duration = previewDuration
        return VStack(alignment: .leading, spacing: 12) {
            DeliveryProgressMark(fraction: progress, complete: false)
            VStack(alignment: .leading, spacing: 4) {
                Text(appLocalized(exporter.status.stage == .processing
                                  ? (isAudio ? "正在导出声音" : "正在导出视频")
                                  : exporter.status.title))
                    .font(.appUI(size: 17, weight: .semibold))
                Text((exporter.status.stage == .processing ? exporter.status.reuse?.detail : nil)
                     ?? appLocalized("可以继续编辑，导出在后台进行"))
                    .font(.appUI(size: 12.5))
                    .foregroundStyle(EditorTheme.secondaryText)
            }
            Rectangle().fill(EditorTheme.hairline).frame(height: 0.5)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                GridRow {
                    kvKey("已完成")
                    kvValue("\(Self.clockText(progress * duration)) / \(Self.clockText(duration))")
                }
                GridRow {
                    if !isAudio {
                        kvKey("编码规格")
                        kvValue("\(exporter.delivery.activeVideoCodec.displayName) · \(exportDimensionsText) · \(exporter.delivery.activeFrameRate.rawValue) fps · \(appLocalized(exporter.delivery.activeQuality.displayName))")
                    }
                }
                GridRow {
                    if let remaining = remainingText {
                        kvKey("剩余约"); kvValue(remaining)
                    } else {
                        kvKey("状态"); kvValue(exporter.status.remainingLabel)
                    }
                }
                GridRow {
                    kvKey("文件")
                    kvValue(exporter.delivery.activeOutputURL?.lastPathComponent ?? "")
                }
            }
            .font(.appUI(size: 13))
        }
        .frame(maxHeight: .infinity, alignment: .center)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(appLocalized("导出进度"))
        .accessibilityValue("\(percent)%")
    }

    private var remainingText: String? {
        let status = exporter.status
        guard status.stage == .processing, status.secondsWithoutProgress < 20,
              let remaining = status.remaining else { return nil }
        return Self.spokenDuration(remaining)
    }

    private func kvKey(_ key: String) -> some View {
        Text(appLocalized(key)).foregroundStyle(EditorTheme.tertiaryText)
    }

    private func kvValue(_ value: String) -> some View {
        Text(value)
            .fontWeight(.medium)
            .foregroundStyle(EditorTheme.primaryText)
            .monospacedDigit()
            .lineLimit(1).truncationMode(.middle)
    }

    @ViewBuilder
    private var doneColumn: some View {
        if let url = completedExportURL {
            VStack(alignment: .leading, spacing: 12) {
                DeliveryProgressMark(fraction: 1, complete: true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(appLocalized("导出完成")).font(.appUI(size: 17, weight: .semibold))
                    Text(String(format: appLocalized("用时 %@"), Self.spokenDuration(exporter.status.elapsed)))
                        .font(.appUI(size: 12.5))
                        .foregroundStyle(EditorTheme.secondaryText)
                }
                HStack(spacing: 10) {
                    AppLineIcon(kind: url.pathExtension == ExportOutputKind.audio.fileExtension ? .waveform : .camera, size: 16)
                        .foregroundStyle(EditorTheme.secondaryText)
                        .frame(width: 34, height: 34)
                        .background(EditorTheme.chrome(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    VStack(alignment: .leading, spacing: 0) {
                        Text(url.lastPathComponent)
                            .font(.appUI(size: 13.5, weight: .medium))
                            .lineLimit(1).truncationMode(.middle)
                        Text(completedFileDetail(url))
                            .font(.appUI(size: 12))
                            .foregroundStyle(EditorTheme.tertiaryText)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(EditorTheme.hairline, lineWidth: 0.5))
                .help(url.path)
                .onDrag { NSItemProvider(object: url as NSURL) }
                HStack(spacing: 8) {
                    Button {
                        resultMonitor.playback.pause()
                        NSWorkspace.shared.open(url)
                    } label: {
                        HStack(spacing: 6) { AppLineIcon(kind: .external, size: 13); Text(appLocalized("打开文件")) }
                    }
                    .buttonStyle(.appSheet)
                    Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                        HStack(spacing: 6) { AppLineIcon(kind: .folder, size: 13); Text("在 Finder 中显示") }
                    }
                    .buttonStyle(.appSheet)
                    .accessibilityLabel(appLocalized("在 Finder 中显示导出文件"))
                }
                Button { showsSupportSheet = true } label: {
                    HStack(spacing: 6) {
                        AppLineIcon(kind: .cup, size: 13)
                        Text("喜欢 DogSC？请作者喝杯咖啡")
                    }
                    .font(.appUI(size: 12.5))
                }
                .buttonStyle(ExportCoffeeLinkStyle())
                .accessibilityIdentifier("export.completed.support")
                .accessibilityHint(appLocalized("打开赞赏码"))
            }
            .frame(maxHeight: .infinity, alignment: .center)
        }
    }

    private func completedFileDetail(_ url: URL) -> String {
        let folder = FileManager.default.displayName(atPath: url.deletingLastPathComponent().path)
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
        guard let size else { return folder }
        let format = exporter.delivery.activeOutputKind == .video
            ? "MP4 (\(exporter.delivery.activeVideoCodec.displayName))" : "M4A (AAC)"
        return "\(folder) · \(format) · \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))"
    }

    private var completedExportURL: URL? {
        guard !exporter.isExporting, !isEditingOutputName,
              exporter.errorMessage == nil, requestFailure == nil else { return nil }
        return exporter.lastExportURL
    }

    private func resetExportCompletionIfNeeded() {
        guard !showsBackgroundResult, !exporter.isExporting, exporter.lastExportURL != nil else { return }
        exporter.resetResultForNewExportSelection()
    }

    private func closeSheet() {
        guard !isEditingOutputName else { cancelOutputNameEditing(); return }
        if phase == .done { finishAndClose() } else { dismiss() }
    }

    private func finishAndClose() {
        showsBackgroundResult = false
        exporter.delivery.continuedInBackground = false
        // Keep the result visible until the native sheet has left the screen.
        finishedURL = completedExportURL
        dismiss()
    }

    /// "3 分 40 秒" / "40 秒" / "1 小时 2 分".
    private static func spokenDuration(_ seconds: TimeInterval) -> String {
        let value = max(Int(seconds.isFinite ? seconds.rounded() : 0), 0)
        if value >= 3_600 {
            return String(format: appLocalized("%d 小时 %d 分"), value / 3_600, (value / 60) % 60)
        }
        if value >= 60 {
            return String(format: appLocalized("%d 分 %d 秒"), value / 60, value % 60)
        }
        return String(format: appLocalized("%d 秒"), value)
    }

    /// Retain tenths on short clips, including subsecond selections.
    static func clockText(_ time: TimeInterval) -> String {
        let seconds = max(time.isFinite ? time : 0, 0)
        if seconds > 0 && seconds < 60 {
            let tenths = max(1, Int((seconds * 10).rounded()))
            let base = ExportStatus.durationText(Double(tenths / 10))
            return tenths % 10 == 0 ? base : base + ".\(tenths % 10)"
        }
        return ExportStatus.durationText(seconds.rounded(.down))
    }

    private var disabledExportReason: String? {
        guard !exporter.isExporting else { return nil }
        if mediaSession.prepared == nil {
            return mediaSession.errorMessage == nil
                ? "预览素材准备完成后即可导出"
                : "请先解决上方的素材错误"
        }
        if isEditingOutputName, let error = outputFileNameValidationError(outputNameDraft) {
            return error
        }
        if selectedOutputURL == nil {
            return "请先选择保存位置"
        }
        if selectedOutputKind == .audio, !preparedMixHasAudio {
            return "当前剪辑没有可导出的声音"
        }
        return nil
    }

    private var canStartExport: Bool {
        mediaSession.prepared != nil
            && selectedOutputURL != nil
            && (!isEditingOutputName || outputFileNameValidationError(outputNameDraft) == nil)
            && (selectedOutputKind == .video || preparedMixHasAudio)
    }

    private var selectedOutputDirectory: String? {
        guard let selectedOutputURL else { return nil }
        return (selectedOutputURL.deletingLastPathComponent().path as NSString)
            .abbreviatingWithTildeInPath
    }

    private var outputEstimate: EditorExportEstimate? {
        return mediaSession.prepared.flatMap {
            EditorExportEstimate.make(
                mediaPlan: $0.plan,
                requestedDimensions: requestedExportDimensions,
                project: editorStore.project,
                outputKind: selectedOutputKind,
                includesAudio: preparedMixHasAudio,
                outputRange: exportScope.outputRange
            )
        }
    }

    private func estimatedCodecSavingPercentage(for estimate: EditorExportEstimate) -> Int? {
        guard selectedOutputKind == .video, selectedVideoCodec == .hevc,
              let requested = requestedExportDimensions,
              ExportSettings(videoCodec: .h264).outputDimensions(for: requested) == exportDimensions,
              let prepared = mediaSession.prepared,
              let reference = EditorExportEstimate.make(
                mediaPlan: prepared.plan,
                requestedDimensions: requested,
                project: editorStore.project, outputKind: .video, includesAudio: preparedMixHasAudio,
                outputRange: exportScope.outputRange, videoCodecOverride: .h264
              ), reference.byteCount > estimate.byteCount else { return nil }
        return Int((100 * (1 - Double(estimate.byteCount) / Double(reference.byteCount))).rounded())
    }

    private var preparedMixHasAudio: Bool {
        guard let composition = mediaSession.prepared?.composition else { return false }
        return !composition.mixedAudioTracks.isEmpty
    }

    private var frameRateBinding: Binding<OutputFrameRate> {
        Binding(
            get: { editorStore.project.exportSettings.frameRate },
            set: { frameRate in
                let codec = selectedVideoCodec
                updateExportSettings(actionName: "调整导出帧率") {
                    $0.frameRate = frameRate
                    $0.videoCodec = codec
                }
            }
        )
    }

    private var videoCodecBinding: Binding<ExportVideoCodec> {
        Binding(get: { selectedVideoCodec }, set: { codec in
            updateExportSettings(actionName: "调整导出编码") { $0.videoCodec = codec }
        })
    }

    private var qualityBinding: Binding<ExportQuality> {
        Binding(get: { editorStore.project.exportSettings.quality }, set: { quality in
            updateExportSettings(actionName: "调整导出画质") { $0.quality = quality }
        })
    }

    private var resolutionBinding: Binding<CanvasResolution> {
        Binding(
            get: { editorStore.project.exportSettings.resolution },
            set: { resolution in
                let codec = selectedVideoCodec
                updateExportSettings(actionName: "调整导出分辨率") {
                    $0.resolution = resolution
                    $0.videoCodec = codec
                }
            }
        )
    }

    private func updateExportSettings(
        actionName: String,
        _ update: (inout ExportSettings) -> Void
    ) {
        var settings = editorStore.project.exportSettings
        update(&settings)
        do {
            try editorStore.replaceExportSettings(
                with: settings,
                actionName: actionName
            )
            requestFailure = nil
        } catch {
            requestFailure = ExportFailure(error.localizedDescription)
        }
    }

    private func startExport() {
        guard commitOutputNameEditing() else { return }
        requestFailure = nil
        copiedDiagnostics = false
        exporter.resetResultForNewExportSelection()
        _ = editorStore.prepareForExternalAction(.export)
        guard let preparedMedia = mediaSession.prepared else {
            requestFailure = ExportFailure(mediaSession.errorMessage ?? appLocalized("导出素材尚未准备完成。"))
            return
        }
        do {
            let project = editorStore.project
            guard let outputURL = selectedOutputURL else {
                requestFailure = ExportFailure(appLocalized("请先选择导出保存位置。"))
                return
            }
            let resources = EditorExportResources(project: project, wallpaperURL: wallpaperURLResolver,
                                                   projectURL: projectAssetURLResolver)
            let request = try EditorExportRequestBuilder.make(
                editorSessionID: editorStore.sessionID,
                mediaGeneration: preparedMedia.generation,
                project: project,
                preparedMedia: preparedMedia,
                wallpaperURL: resources.wallpaper,
                sceneWallpaperURLs: resources.scenes,
                stickerURLs: resources.stickers,
                outputURL: outputURL,
                outputKind: selectedOutputKind,
                outputRange: try exportScope.validatedRange(in: preparedMedia.plan.timelineMap)
            )
            exporter.delivery = ExportSheetSession(activeOutputURL: outputURL,
                activeOutputKind: selectedOutputKind,
                activeDuration: exportScope.outputRange?.duration ?? mediaSession.outputDuration,
                activeVideoCodec: selectedVideoCodec, activeDimensions: exportDimensions,
                activeFrameRate: project.exportSettings.frameRate, activeQuality: project.exportSettings.quality)
            showsBackgroundResult = false
            exporter.export(request: request)
        } catch {
            requestFailure = ExportFailure(error: error, settings: editorStore.project.exportSettings,
                                           kind: selectedOutputKind, range: exportScope.outputRange)
        }
    }

    private func prepareSuggestedOutputURLIfNeeded() {
        guard selectedOutputURL == nil else { return }
        refreshSuggestedOutputURL()
    }

    private func refreshAutomaticOutputNameIfNeeded() {
        guard customOutputBaseName == nil,
              !isEditingOutputName,
              !exporter.isExporting else { return }
        refreshSuggestedOutputURL()
    }

    private func refreshSuggestedOutputURL() {
        do {
            let directory = outputDirectoryURL ?? AppPreferences.exportDirectoryURL
            if let customOutputBaseName {
                selectedOutputURL = try EditorExportRequestBuilder.makeOutputURL(
                    in: directory,
                    baseName: customOutputBaseName,
                    outputKind: selectedOutputKind
                )
            } else {
                selectedOutputURL = try EditorExportRequestBuilder.makeDefaultOutputURL(
                    for: editorStore.project,
                    preferredProjectName: suggestedProjectName,
                    outputKind: selectedOutputKind,
                    directoryURL: directory
                )
            }
            requestFailure = nil
        } catch {
            selectedOutputURL = nil
            requestFailure = ExportFailure(error.localizedDescription)
        }
    }

    private func beginOutputNameEditing() {
        outputNameDraft = selectedOutputURL?.deletingPathExtension().lastPathComponent
            ?? projectDisplayName
        outputNameAtEditingStart = outputNameDraft
        outputNameError = nil
        isEditingOutputName = true
        DispatchQueue.main.async { outputNameFocused = true }
    }

    @discardableResult
    private func commitOutputNameEditing() -> Bool {
        guard isEditingOutputName else { return true }
        if let error = outputFileNameValidationError(outputNameDraft) {
            outputNameError = error
            outputNameFocused = true
            return false
        }
        let baseName = normalizedOutputFileName(outputNameDraft)
        if baseName != outputNameAtEditingStart {
            customOutputBaseName = baseName
            refreshSuggestedOutputURL()
        }
        guard selectedOutputURL != nil else { return false }
        isEditingOutputName = false
        outputNameFocused = false
        outputNameError = nil
        return true
    }

    private func cancelOutputNameEditing() {
        isEditingOutputName = false
        outputNameFocused = false
        outputNameError = nil
    }

    private func normalizedOutputFileName(_ text: String) -> String {
        var name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // The extension is displayed separately and follows the output kind.
        for ext in [ExportOutputKind.video.fileExtension, ExportOutputKind.audio.fileExtension] {
            if name.lowercased().hasSuffix("." + ext.lowercased()) {
                name.removeLast(ext.count + 1)
                break
            }
        }
        return name.trimmingCharacters(in: .whitespaces)
    }

    private func outputFileNameValidationError(_ text: String) -> String? {
        let name = normalizedOutputFileName(text)
        if name.isEmpty { return "请输入文件名。" }
        if name == "." || name == ".." { return "文件名不能是 . 或 ..。" }
        let forbidden = CharacterSet(charactersIn: "/:")
            .union(.newlines)
            .union(.controlCharacters)
        if name.rangeOfCharacter(from: forbidden) != nil {
            return "文件名不能包含 /、: 或换行。"
        }
        return nil
    }

    private func chooseOutputLocation() {
        guard commitOutputNameEditing() else { return }
        AppFilePanel.open(configure: { panel in
            panel.title = appLocalized("选择导出文件夹")
            panel.prompt = appLocalized("选择")
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.directoryURL = selectedOutputURL?.deletingLastPathComponent()
                ?? outputDirectoryURL
                ?? AppPreferences.exportDirectoryURL
        }) { urls in
            guard let directory = urls?.first else { return }
            outputDirectoryURL = directory
            AppPreferences.rememberExportDirectory(directory)
            refreshSuggestedOutputURL()
        }
    }

    private var suggestedProjectName: String {
        exportScope.outputRange == nil
            ? projectDisplayName
            : "\(projectDisplayName)-\(appLocalized("选区"))"
    }

    private var exportActionTitle: String {
        if exportScope.outputRange == nil {
            return appLocalized(selectedOutputKind == .video ? "开始导出视频" : "开始导出音频")
        }
        return appLocalized(selectedOutputKind == .video ? "开始导出选区视频" : "开始导出选区音频")
    }
}

/// Isolates 60–120 Hz hover scrubbing so hovering over the export preview never
/// rebuilds `ExportSheet` or the live Metal `CanvasPreview` underneath.
/// Only a file that has been written gets a check.
/// Progress stays below 100% through mixing and final file publication.
private struct DeliveryProgressMark: View {
    let fraction: Double
    let complete: Bool

    var body: some View {
        HStack(spacing: 18) {
            ZStack {
                DogMark(size: 66)
                if complete {
                    AppLineIcon(kind: .check, size: 14)
                        .foregroundStyle(EditorTheme.onAccentFill)
                        .frame(width: 21, height: 21)
                        .background(EditorTheme.accent, in: Circle())
                        .padding(2.5).background(EditorTheme.panelSurface, in: Circle())
                        .offset(x: 21, y: 19)
                } else {
                    Circle().strokeBorder(EditorTheme.hairline, lineWidth: 2)
                    Circle().inset(by: 1).trim(from: 0, to: fraction)
                        .stroke(EditorTheme.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(SpringMotion.progress, value: fraction)
                }
            }
            .frame(width: 78, height: 78)
            Text("\(Int((fraction * 100).rounded()))%")
                .font(.appUI(size: 25, weight: .semibold)).monospacedDigit()
                .foregroundStyle(EditorTheme.primaryText)
        }
        .accessibilityHidden(true)
    }
}

private struct ExportPreviewScrubOverlay: View {
    let start: TimeInterval
    let duration: TimeInterval
    let restingFraction: Double
    let runningFraction: Double?
    let canHoverScrub: Bool
    let playbackController: EditorPlaybackController
    @State private var hoverFraction: Double?

    var body: some View {
        let fraction = runningFraction ?? hoverFraction ?? restingFraction
        GeometryReader { proxy in
            VStack {
                HStack {
                    Text(ExportSheet.clockText(fraction * duration))
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    Spacer()
                }
                Spacer()
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.45))
                    Capsule().fill(Color.white).frame(width: max(0, (proxy.size.width - 20) * fraction))
                }
                .frame(height: 3)
            }
            .padding(10)
            .frame(width: proxy.size.width, height: proxy.size.height)
            .contentShape(Rectangle())
            .onContinuousHover { hover in
                guard canHoverScrub, duration > 0, proxy.size.width > 0 else { return }
                switch hover {
                case let .active(location):
                    let p = min(max(Double(location.x / proxy.size.width), 0), 1)
                    hoverFraction = p
                    playbackController.updateHoverPreview(to: start + p * duration)
                case .ended:
                    hoverFraction = nil
                    playbackController.endHoverPreview()
                }
            }
        }
    }
}

/// The quiet coffee line under a finished export.
private struct ExportCoffeeLinkStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Surface(configuration: configuration)
    }

    private struct Surface: View {
        let configuration: Configuration
        @State private var hovered = false
        var body: some View {
            configuration.label
                .foregroundStyle(hovered ? EditorTheme.secondaryText : EditorTheme.tertiaryText)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(EditorTheme.chrome(hovered ? 0.045 : 0), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .padding(.leading, -6)
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
        }
    }
}
