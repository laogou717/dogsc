import AudioToolbox
import AVFoundation
import CoreImage
import CoreText
import ImageIO
import AppKit
import RecorderCore
import SwiftUI
import UniformTypeIdentifiers

/// One undoable edit of the timeline from an inspector control.
@MainActor
func commitTimelineEdit(_ store: EditorStore, action: String, scope: EditorInteractionCommandScope = .selection,
                        _ body: @escaping (inout ProjectTimeline) -> Void) {
    _ = store.beginContinuousInteraction(commandScope: scope)
    store.updateInteraction { project in body(&project.timeline) }
    do { _ = try store.commitInteraction(actionName: action) }
    catch {
        store.cancelInteraction()
        store.reportError?(error.localizedDescription)
    }
}

struct EditorAudioClipInspector: View {
    let editorStore: EditorStore
    let clipID: UUID

    private var clip: AudioClip? {
        editorStore.previewProject.timeline.audioClips.first { $0.id == clipID }
    }

    private func audioSlider(_ title: String, _ keyPath: WritableKeyPath<AudioClip, Double>,
                             _ range: ClosedRange<Double>, _ format: EditorSliderValueFormat, resetValue: Double) -> some View {
        let id = clipID
        return timelineSlider(editorStore, title, range, resetValue: resetValue, format: format,
            get: { $0.audioClips.first { $0.id == id }?[keyPath: keyPath] ?? 0 },
            set: { timeline, value in
                guard let i = timeline.audioClips.firstIndex(where: { $0.id == id }) else { return }
                timeline.audioClips[i][keyPath: keyPath] = value
            })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: EditorInterfaceSpacing.sectionGap) {
            if let clip {
                let defaults = EditorAudioClipDefaults(clip)
                Text(verbatim: editorStore.previewProject.timeline.mediaAssets.first { $0.path == clip.sourcePath }?.displayName
                     ?? URL(fileURLWithPath: clip.sourcePath).lastPathComponent)
                    .font(EditorTypography.helper).foregroundStyle(EditorTheme.tertiaryText)
                    .lineLimit(1).truncationMode(.middle)
                EditorInspectorSection("类型", icon: .list) {
                    EditorSegmentedControl(
                        options: [AudioClipKind.music, .voiceover, .effect],
                        title: { $0.title },
                        selection: Binding(
                            get: { clip.kind },
                            set: { kind in
                                commitTimelineEdit(editorStore, action: "更改音频类型") { timeline in
                                    guard let i = timeline.audioClips.firstIndex(where: { $0.id == clipID }) else { return }
                                    timeline.audioClips[i].kind = kind
                                    if kind == .voiceover { timeline.audioClips[i].ducksUnderSpeech = false }
                                }
                            }
                        )
                    )
                }
                EditorInspectorSection("音量", icon: .speaker) {
                    audioSlider("音量", \.volume, 0...1, .percent, resetValue: defaults.volume)
                    EditorToggle(isOn: Binding(
                        get: { clip.isMuted },
                        set: { value in
                            commitTimelineEdit(editorStore, action: "切换音频静音") { timeline in
                                guard let i = timeline.audioClips.firstIndex(where: { $0.id == clipID }) else { return }
                                timeline.audioClips[i].isMuted = value
                            }
                        }
                    ), title: "静音")
                    if clip.kind != .voiceover {
                        EditorToggle(isOn: Binding(
                            get: { clip.ducksUnderSpeech },
                            set: { value in
                                commitTimelineEdit(editorStore, action: "切换人声避让") { timeline in
                                    guard let i = timeline.audioClips.firstIndex(where: { $0.id == clipID }) else { return }
                                    timeline.audioClips[i].ducksUnderSpeech = value
                                }
                            }
                        ), title: "有人说话时自动压低")
                        .help(appLocalized("根据字幕和未静音的旁白片段压低音量"))
                    }
                }
                EditorInspectorSection("进入与退出", icon: .swap) {
                    audioSlider("淡入", \.fadeIn, 0...5, .seconds, resetValue: defaults.fadeIn)
                    audioSlider("淡出", \.fadeOut, 0...5, .seconds, resetValue: defaults.fadeOut)
                }
                Button(role: .destructive) {
                    do { try editorStore.removeSelectedOverlay(actionName: "删除音频") }
                    catch { editorStore.reportError?(error.localizedDescription) }
                } label: { Text(appLocalized("删除音频")) }
                .buttonStyle(.editorDestructive)
            }
        }
    }
}

extension EditorStore {
    /// A new subtitle at the playhead (two seconds, never overlapping).
    func addSubtitleAtPlayhead() {
        let duration = outputDuration()
        var start = min(max(playheadTime(), 0), max(duration - 0.3, 0))
        let cues = project.timeline.subtitleCues
        if let current = cues.first(where: { $0.timing.contains(start) }) { start = current.timing.endTime }
        var end = min(start + 2, duration)
        if let next = cues.first(where: { $0.timing.startTime > start }) { end = min(end, next.timing.startTime) }
        guard end - start > 0.1 else { return }
        let cue = SubtitleCue(timing: OverlayTiming(startTime: start, duration: end - start), text: appLocalized("新字幕"))
        var timeline = project.timeline
        timeline.subtitleCues.append(cue)
        timeline.subtitleCues.sort { $0.timing.startTime < $1.timing.startTime }
        try? replaceTimeline(with: timeline, actionName: "添加字幕")
        selection = .subtitle(cue.id)
    }

    func importSRT() {
        AppFilePanel.open(configure: { panel in
            panel.allowedContentTypes = [UTType(filenameExtension: "srt") ?? .plainText]
        }) { urls in
            guard let url = urls?.first else { return }
            Task { @MainActor in
                do {
                    let text = try await Task.detached(priority: .userInitiated) { () -> String in
                        if let utf8 = try? String(contentsOf: url, encoding: .utf8) {
                            return utf8
                        }
                        var usedEncoding: String.Encoding = .utf8
                        return try String(contentsOf: url, usedEncoding: &usedEncoding)
                    }.value
                    let cues = SubtitleSRT.decode(text)
                    guard !cues.isEmpty else {
                        self.reportError?(appLocalized("未在 SRT 文件中解析出有效字幕。"))
                        return
                    }
                    try self.replaceSubtitles(cues, actionName: "导入字幕")
                } catch {
                    self.reportError?(error.localizedDescription)
                }
            }
        }
    }

    func exportSRT() {
        let cues = project.timeline.subtitleCues
        let title = project.title
        Task { @MainActor in
            guard let url = await AppFilePanel.save(configure: { panel in
                panel.allowedContentTypes = [UTType(filenameExtension: "srt") ?? .plainText]
                panel.nameFieldStringValue = "\(title).srt"
            }) else { return }
            let primaryContent = SubtitleSRT.encode(cues)
            let secondaryContent: String? = cues.contains(where: { $0.secondaryText?.isEmpty == false })
                ? SubtitleSRT.encode(cues, secondary: true)
                : nil
            let secondaryURL = url.deletingPathExtension().appendingPathExtension("secondary.srt")
            do {
                try await Task.detached(priority: .userInitiated) {
                    try primaryContent.write(to: url, atomically: true, encoding: .utf8)
                    if let secondaryContent {
                        try secondaryContent.write(to: secondaryURL, atomically: true, encoding: .utf8)
                    }
                }.value
            } catch {
                self.reportError?(error.localizedDescription)
            }
        }
    }

}

struct EditorSubtitleStyleControls: View {
    let editorStore: EditorStore
    var selectedIDs: Set<UUID>? = nil
    @State private var showsFonts = false

    private var styles: [SubtitleStyle] {
        let timeline = editorStore.previewProject.timeline
        guard let selectedIDs else { return [timeline.subtitleStyle] }
        return timeline.subtitleCues.compactMap {
            selectedIDs.contains($0.id) ? ($0.styleOverride ?? timeline.subtitleStyle) : nil
        }
    }
    private var style: SubtitleStyle { styles.first ?? editorStore.previewProject.timeline.subtitleStyle }

    private func styleSlider(_ title: String, _ keyPath: WritableKeyPath<SubtitleStyle, Double>,
                             _ range: ClosedRange<Double>) -> some View {
        let values = styles.map { $0[keyPath: keyPath] }
        return EditorTransactionalSliderRow(editorStore: editorStore, title: title,
            value: Binding(get: { style[keyPath: keyPath] }, set: { value in
                editorStore.updateInteraction { $0.timeline.updateSubtitleStyle(ids: selectedIDs) { $0[keyPath: keyPath] = value } }
            }), range: range, resetValue: SubtitleStyle()[keyPath: keyPath], commandScope: .project, format: .percent,
            mixedValues: Set(values).count > 1, onError: { editorStore.reportError?($0) })
    }

    private func setStyle(_ action: String, _ body: @escaping (inout SubtitleStyle) -> Void) {
        commitTimelineEdit(editorStore, action: action, scope: .project) { $0.updateSubtitleStyle(ids: selectedIDs, body) }
    }

    private var fontName: String {
        let style = self.style
        return style.fontFamily ?? {
            switch style.font {
            case .system: appLocalized("系统默认")
            case .rounded: appLocalized("系统圆体")
            case .serif: appLocalized("系统衬线")
            case .mono: appLocalized("系统等宽")
            }
        }()
    }

    private var colorBinding: Binding<HexColor> {
        Binding(
            get: { style.textColor },
            set: { color in
                editorStore.updateInteraction { $0.timeline.updateSubtitleStyle(ids: selectedIDs) { $0.textColor = color } }
            }
        )
    }

    var body: some View {
        let selected = styles
        let allBold = selected.allSatisfy(\.bold)
        let allSecondary = selected.allSatisfy(\.showsSecondary)
        let mixedFont = selected.contains { $0.fontFamily != selected.first?.fontFamily ||
            ($0.fontFamily == nil && $0.font != selected.first?.font) }
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Button { showsFonts = true } label: {
                    HStack {
                        Text(mixedFont ? "—" : fontName).lineLimit(1)
                        Spacer(minLength: 4)
                        AppLineIcon(kind: .chevronDown, size: 9)
                            .foregroundStyle(EditorTheme.secondaryText)
                    }
                    .font(EditorTypography.controlLabel)
                    .foregroundStyle(EditorTheme.primaryText)
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                    .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: EditorInterfaceRadius.control))
                .help(appLocalized("字体"))
                .editorPopover(isPresented: $showsFonts, arrowEdge: .trailing) {
                    FontFamilyPicker(selected: style.fontFamily, mixedValues: mixedFont) { family in
                        setStyle("更改字幕字体") {
                            $0.fontFamily = family
                            if family == nil { $0.font = .system }
                        }
                    }
                }
                Button {
                    setStyle("切换字幕粗体") { $0.bold = !allBold }
                } label: {
                    Text("B")
                        .font(.appUI(size: 13, weight: .bold))
                        .frame(width: 28, height: 28)
                        .background(allBold ? EditorTheme.selectionWash : EditorTheme.controlWell,
                                    in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
                }
                .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: EditorInterfaceRadius.control))
                .foregroundStyle(EditorTheme.primaryText)
                .help(appLocalized("粗体"))
                .accessibilityLabel(appLocalized("粗体"))
                .overlay(alignment: .bottom) {
                    if !allBold && selected.contains(where: \.bold) {
                        Capsule().fill(EditorTheme.secondaryText).frame(width: 8, height: 1.5).padding(.bottom, 3)
                    }
                }
                .accessibilityAddTraits(allBold ? .isSelected : [])
            }
            EditorTransactionalColorInput(
                editorStore: editorStore,
                title: "文字颜色",
                value: colorBinding,
                commandScope: .project,
                actionName: "更改字幕颜色",
                onError: { editorStore.reportError?($0) },
                mixedValues: selected.contains { $0.textColor != selected.first?.textColor }
            )
            styleSlider("字号", \.fontScale, 0.02...0.09)
            styleSlider("底框", \.backgroundOpacity, 0...1)
            styleSlider("离底部", \.bottomMargin, 0.02...0.6)
            EditorSegmentedControl(
                options: SubtitleEntrance.allCases,
                title: { entrance in
                    switch entrance {
                    case .none: appLocalized("无")
                    case .fade: appLocalized("淡入")
                    case .rise: appLocalized("上浮")
                    case .pop: appLocalized("弹出")
                    case .typewriter: appLocalized("打字")
                    }
                },
                selection: Binding(get: { style.entrance }, set: { value in setStyle("更改字幕动画") { $0.entrance = value } }),
                mixedValues: selected.contains { $0.entrance != selected.first?.entrance }
            )
            EditorToggle(isOn: Binding(
                get: { allSecondary },
                set: { value in setStyle("切换第二语言") { $0.showsSecondary = value } }
            ), title: !allSecondary && selected.contains(where: \.showsSecondary)
                ? appLocalized("显示第二语言") + "  —" : "显示第二语言")
            if let selectedIDs, editorStore.previewProject.timeline.subtitleCues.contains(where: {
                selectedIDs.contains($0.id) && $0.styleOverride != nil
            }) {
                Button(appLocalized("恢复全片字幕样式")) {
                    commitTimelineEdit(editorStore, action: "恢复全片字幕样式", scope: .project) { timeline in
                        for i in timeline.subtitleCues.indices where selectedIDs.contains(timeline.subtitleCues[i].id) {
                            timeline.subtitleCues[i].styleOverride = nil
                        }
                    }
                }
                .buttonStyle(.editorGhost)
            }
        }
    }
}

/// Right inspector for a selected subtitle: its words (and second
/// language), its time, and its individual appearance.
struct EditorSubtitleInspector: View {
    let editorStore: EditorStore
    let selectedID: UUID?

    private func setText(_ id: UUID, _ value: String, secondary: Bool) {
        var timeline = editorStore.project.timeline
        guard let i = timeline.subtitleCues.firstIndex(where: { $0.id == id }) else { return }
        if secondary { timeline.subtitleCues[i].secondaryText = value.isEmpty ? nil : value }
        else { timeline.subtitleCues[i].text = value }
        do { try editorStore.replaceTimeline(with: timeline, actionName: "编辑字幕") }
        catch { editorStore.reportError?(error.localizedDescription) }
    }

    private var cue: SubtitleCue? {
        editorStore.previewProject.timeline.subtitleCues.first { $0.id == selectedID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: EditorInterfaceSpacing.sectionGap) {
            if let cue {
                EditorInspectorSection("字幕", showsTitle: false) {
                    EditorCommittingTextField(
                        title: appLocalized("文字"),
                        text: cue.text,
                        onCommit: { value in setText(cue.id, value, secondary: false) }
                    )
                    .id("text-\(cue.id)-\(cue.text)")
                    if (cue.styleOverride ?? editorStore.previewProject.timeline.subtitleStyle).showsSecondary {
                        EditorCommittingTextField(
                            title: appLocalized("第二语言"),
                            text: cue.secondaryText ?? "",
                            onCommit: { value in setText(cue.id, value, secondary: true) }
                        )
                        .id("secondary-\(cue.id)-\(cue.secondaryText ?? "")")
                    }
                    Text(SubtitleSRTDisplay.time(cue.timing.startTime) + " – " + SubtitleSRTDisplay.time(cue.timing.endTime))
                        .font(EditorTypography.helper.monospacedDigit())
                        .foregroundStyle(EditorTheme.tertiaryText)
                }
                EditorInspectorSection("本条字幕的样式", icon: .subtitle) {
                    EditorSubtitleStyleControls(editorStore: editorStore, selectedIDs: [cue.id])
                }
                Button(role: .destructive) {
                    do { try editorStore.removeSelectedOverlay(actionName: "删除字幕") }
                    catch { editorStore.reportError?(error.localizedDescription) }
                } label: { Text(appLocalized("删除字幕")) }
                .buttonStyle(.editorDestructive)
            }
        }
    }
}

/// Enumerate fonts away from the menu's first render. Core Text is safe to
/// query on a background task; NSFontManager's initial catalog lookup was
/// blocking the main thread before the popover could appear.
@MainActor
final class EditorFontFamilyCatalog: ObservableObject {
    static let shared = EditorFontFamilyCatalog()
    @Published private(set) var families: [String] = []
    private var task: Task<Void, Never>?

    func prepare() {
        guard task == nil else { return }
        task = Task {
            let names = await Task.detached(priority: .userInitiated) {
                (CTFontManagerCopyAvailableFontFamilyNames() as? [String] ?? [])
                    .filter { !$0.hasPrefix(".") }
                    .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            }.value
            families = names
        }
    }
}

/// Every installed font family, searchable, each shown in its own face.
struct FontFamilyPicker: View {
    let selected: String?
    var mixedValues = false
    var defaultTitle = "系统默认"
    let onPick: (String?) -> Void
    @State private var query = ""
    @ObservedObject private var catalog = EditorFontFamilyCatalog.shared

    private var results: [String] {
        query.isEmpty ? catalog.families : catalog.families.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                EditorSymbol("magnifyingglass", size: 11).font(.system(size: 11)).foregroundStyle(EditorTheme.secondaryText)
                EditorPromptField(title: appLocalized("搜索字体"), text: $query)
                    .font(.appUI(size: 12))
            }
            .padding(10)
            Rectangle().fill(EditorTheme.hairline).frame(height: 1)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    row(nil, title: appLocalized(defaultTitle))
                    ForEach(results, id: \.self) { family in
                        row(family, title: family)
                    }
                }
                .padding(4)
            }
        }
        .frame(width: 260, height: 360)
        .task { catalog.prepare() }
    }

    private func row(_ family: String?, title: String) -> some View {
        let isSelected = !mixedValues && family == selected
        return Button { onPick(family) } label: {
            HStack {
                Text(title).font(family.map { .custom($0, size: 13) } ?? .appUI(size: 13)).lineLimit(1)
                Spacer(minLength: 4)
                if isSelected { EditorSymbol("checkmark", size: 10).font(.system(size: 10, weight: .bold)) }
            }
            .foregroundStyle(EditorTheme.primaryText)
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 6).fill(isSelected ? EditorTheme.chrome(0.07) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 6, showsHover: !isSelected))
    }
}

/// Left 字幕 page: add subtitles, bring them in or out, ask the AI, proofread
/// every line in one list, and set the look all subtitles share.
struct EditorTextLibrary: View {
    let editorStore: EditorStore
    @ObservedObject private var timelineChannel: EditorPreviewChannel
    let onAskAI: () -> Void
    @AppStorage("editor.subtitles.styleExpanded") private var showsStyle = false

    init(editorStore: EditorStore, onAskAI: @escaping () -> Void) {
        self.editorStore = editorStore
        self.onAskAI = onAskAI
        _timelineChannel = ObservedObject(wrappedValue: editorStore.timelinePreview.timelineChannel)
    }

    private var cues: [SubtitleCue] { editorStore.previewProject.timeline.subtitleCues }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Button { editorStore.addSubtitleAtPlayhead() } label: {
                    HStack(spacing: 5) {
                        AppLineIcon(kind: .plus, size: 12)
                        Text(appLocalized("在播放头添加"))
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.editorQuiet)
                EditorActionMenu(title: "更多字幕操作", items: [
                    .action("用 AI 生成字幕", systemImage: "sparkles") { onAskAI() },
                    .action("整理字幕", systemImage: "wand.and.stars", detail: "整理文字，保留字幕时间",
                            isEnabled: !cues.isEmpty) { tidy() },
                    .action("对齐语音", systemImage: "waveform", detail: "微调字幕两端的短暂静音",
                            isEnabled: !cues.isEmpty) { alignToSpeech() },
                    .separator,
                    .action("导入 SRT…", systemImage: "square.and.arrow.down") { editorStore.importSRT() },
                    .action("导出 SRT…", systemImage: "square.and.arrow.up", isEnabled: !cues.isEmpty) { editorStore.exportSRT() }
                ]) {
                    EditorToolbarIconSurface(systemName: "ellipsis")
                        .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
                }
            }

            EditorDisclosure("全部字幕的样式", expanded: $showsStyle) {
                EditorSubtitleStyleControls(editorStore: editorStore)
            }

            if cues.isEmpty {
                VStack(spacing: 6) {
                    Text(appLocalized("还没有字幕"))
                        .font(.appUI(size: 13, weight: .medium))
                        .foregroundStyle(EditorTheme.secondaryText)
                    Text(appLocalized("在播放头添加，或用 AI 从语音生成"))
                        .font(EditorTypography.helper)
                        .foregroundStyle(EditorTheme.tertiaryText)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            } else {
                LazyVStack(spacing: 2) {
                    ForEach(cues) { cue in
                        EditorSubtitleLine(editorStore: editorStore, cue: cue,
                                           selected: editorStore.selection == .subtitle(cue.id))
                            .equatable()
                    }
                }
            }
        }
    }

    private func tidy() {
        do { try editorStore.replaceSubtitles(SubtitleText.normalized(cues), actionName: "整理字幕") }
        catch { editorStore.reportError?(error.localizedDescription) }
    }

    private func alignToSpeech() {
        Task { @MainActor in
            do { _ = try await AgentBridgeServer.shared.perform("subtitles.alignToSpeech", [:]) }
            catch { editorStore.reportError?(error.localizedDescription) }
        }
    }
}

/// One subtitle line. Typing previews live (canvas and inspector follow
/// each keystroke) and is written to the project once, when focus leaves,
/// as one undo step. Return with the caret inside the text splits the line
/// there into two, timed from the speech; clicking a line moves the
/// playhead to it.
private struct EditorSubtitleLine: View, @MainActor Equatable {
    let editorStore: EditorStore
    let cue: SubtitleCue
    let selected: Bool
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.editorStore === rhs.editorStore && lhs.cue == rhs.cue && lhs.selected == rhs.selected
    }

    @State private var draft: String?
    @State private var hovered = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(SubtitleSRTDisplay.time(cue.timing.startTime))
                .font(.appUI(size: 13).monospacedDigit())
                .foregroundStyle(EditorTheme.tertiaryText)
                .frame(width: 64, alignment: .leading)
            SubtitleLineField(
                text: Binding(get: { draft ?? cue.text }, set: { value in
                    draft = value
                    preview(value)
                }),
                onSplit: split,
                onCommit: commit,
                onFocus: { isFocused in
                    if isFocused { select() } else { commit() }
                })
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(selected ? EditorTheme.controlWell : EditorTheme.controlWell.opacity(hovered ? 0.55 : 0)))
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .animation(SpringMotion.contact, value: hovered)
        .onTapGesture(perform: select)
        .onDisappear(perform: commit)
    }

    /// Splits a translation at about `share` of its length, on the closest
    /// break (space or punctuation) so words stay whole. Either half can be
    /// nil when the translation is too short to split.
    static func splitSecondary(_ text: String, share: Double) -> (String?, String?) {
        let chars = Array(text)
        guard chars.count > 1 else { return (text.isEmpty ? nil : text, nil) }
        let target = Int((Double(chars.count) * share).rounded())
        let breaks = chars.indices.filter { i in
            i > 0 && i < chars.count && (chars[i] == " " || ",.;:!?，。；：！？、".contains(chars[i - 1]))
        }
        let cut = breaks.min { abs($0 - target) < abs($1 - target) } ?? min(max(target, 1), chars.count - 1)
        let head = String(chars[..<cut]).trimmingCharacters(in: .whitespaces)
        let tail = String(chars[cut...]).trimmingCharacters(in: .whitespaces)
        return (head.isEmpty ? nil : head, tail.isEmpty ? nil : tail)
    }

    /// Selecting a line puts the playhead on it, so the picture shows it.
    private func select() {
        if editorStore.selection != .subtitle(cue.id) { editorStore.selection = .subtitle(cue.id) }
        let t = editorStore.playheadTime()
        if t < cue.timing.startTime || t >= cue.timing.endTime {
            editorStore.seekPlayhead(cue.timing.startTime + 0.01)
        }
    }

    /// The draft shows on the canvas and in the inspector as it is typed.
    private func preview(_ value: String) {
        let id = cue.id
        if editorStore.interaction?.selection != .subtitle(id) {
            editorStore.beginInteraction(tool: .select, selection: .subtitle(id),
                                         replacementPolicy: .commit(actionName: "编辑字幕"))
        }
        editorStore.updateTimelineInteraction { project in
            guard let i = project.timeline.subtitleCues.firstIndex(where: { $0.id == id }) else { return }
            project.timeline.subtitleCues[i].text = value
        }
    }

    private func commit() {
        guard draft != nil else { return }
        draft = nil
        guard editorStore.interaction?.selection == .subtitle(cue.id) else { return }
        do { _ = try editorStore.commitInteraction(actionName: "编辑字幕") }
        catch {
            editorStore.cancelInteraction()
            editorStore.reportError?(error.localizedDescription)
        }
    }

    /// Splits at the caret into two lines with matching times.
    private func split(at offset: Int) {
        let text = draft ?? cue.text
        guard offset > 0, offset < text.count else { return }
        let head = String(text.prefix(offset)).trimmingCharacters(in: .whitespaces)
        let tail = String(text.dropFirst(offset)).trimmingCharacters(in: .whitespaces)
        guard !head.isEmpty, !tail.isEmpty else { return }
        draft = nil
        editorStore.cancelInteraction()
        var timeline = editorStore.project.timeline
        guard let i = timeline.subtitleCues.firstIndex(where: { $0.id == cue.id }) else { return }
        var original = timeline.subtitleCues[i]
        original.text = text
        let at = AgentBridgeServer.shared.splitTime(for: original, atCharacter: offset)
        var first = original
        first.text = head
        first.timing = OverlayTiming(startTime: original.timing.startTime, duration: max(at - original.timing.startTime, 0.1))
        // The second language is split too, at the same share of its text,
        // nudged to the nearest space or punctuation so no word is cut.
        let secondary = original.secondaryText.map { Self.splitSecondary($0, share: Double(offset) / Double(max(text.count, 1))) }
        first.secondaryText = secondary?.0
        var second = original
        second.id = UUID()
        second.timing = OverlayTiming(startTime: at, duration: max(original.timing.endTime - at, 0.1))
        second.text = tail
        second.secondaryText = secondary?.1
        timeline.subtitleCues[i] = first
        timeline.subtitleCues.insert(second, at: i + 1)
        do {
            try editorStore.replaceTimeline(with: timeline, actionName: "拆分字幕")
            editorStore.selection = .subtitle(second.id)
        } catch { editorStore.reportError?(error.localizedDescription) }
    }
}

/// An AppKit text field: it knows the caret, so Return can split there, and
/// keeps its own typing undo while it has focus.
private struct SubtitleLineField: NSViewRepresentable {
    @Environment(\.libraryPageActive) private var pageActive
    @Binding var text: String
    let onSplit: (Int) -> Void
    let onCommit: () -> Void
    let onFocus: (Bool) -> Void

    func makeNSView(context: Context) -> NSTextField {
        let field = SplittingTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.lineBreakMode = .byWordWrapping
        field.usesSingleLineMode = false
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.font = .systemFont(ofSize: 14)
        field.textColor = NSColor(EditorTheme.primaryText)
        field.delegate = context.coordinator
        field.stringValue = text
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if !pageActive, field.currentEditor() != nil {
            // AppKit field editors outlive a page fade. Finish the edit once,
            // after this SwiftUI update, without stealing focus from the new page.
            DispatchQueue.main.async { [weak field, coordinator = context.coordinator] in
                guard let field, !coordinator.parent.pageActive,
                      let editor = field.currentEditor(), field.window?.firstResponder === editor else { return }
                field.window?.makeFirstResponder(nil)
            }
        }
        if field.currentEditor() == nil, field.stringValue != text { field.stringValue = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextField, context: Context) -> CGSize? {
        let width = proposal.width ?? 200
        let height = nsView.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 1000)).height ?? 18
        return CGSize(width: width, height: max(height, 18))
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SubtitleLineField
        init(_ parent: SubtitleLineField) { self.parent = parent }

        func controlTextDidBeginEditing(_ obj: Notification) { parent.onFocus(true) }
        func controlTextDidEndEditing(_ obj: Notification) { parent.onFocus(false) }
        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        /// Return splits the line at the caret into two lines (at either end
        /// it just finishes the edit). ⌥Return or ⇧Return inserts nothing and
        /// finishes too.
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:))
                    || selector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) else { return false }
            let location = textView.selectedRange().location
            let text = textView.string
            let offset = (text as NSString).substring(to: min(location, (text as NSString).length)).count
            let modifiers = NSEvent.modifierFlags.intersection([.option, .shift])
            if modifiers.isEmpty, offset > 0, offset < text.count {
                parent.text = text
                DispatchQueue.main.async { [parent] in parent.onSplit(offset) }
            } else {
                parent.onCommit()
            }
            control.window?.makeFirstResponder(nil)
            return true
        }
    }
}

private final class SplittingTextField: NSTextField {
    override var acceptsFirstResponder: Bool { true }
}

enum SubtitleSRTDisplay {
    static func time(_ t: TimeInterval) -> String {
        let total = Int(max(t, 0) * 100)
        return String(format: "%02d:%02d.%02d", total / 6000, total / 100 % 60, total % 100)
    }
}

/// The editor's own bar slider for post-production values: live preview while
/// dragging, one undo step on release, double-click for precise entry.
@MainActor
func timelineSlider(
    _ store: EditorStore,
    _ title: String,
    _ range: ClosedRange<Double>,
    resetValue: Double,
    format: EditorSliderValueFormat,
    get: @escaping (ProjectTimeline) -> Double,
    set: @escaping (inout ProjectTimeline, Double) -> Void
) -> some View {
    EditorTransactionalSliderRow(
        editorStore: store,
        title: title,
        value: Binding(
            get: { get(store.previewProject.timeline) },
            set: { value in store.updateInteraction { set(&$0.timeline, value) } }
        ),
        range: range,
        resetValue: resetValue,
        commandScope: .selection,
        format: format,
        onError: { store.reportError?($0) }
    )
}

struct EditorVideoClipInspector: View {
    private static let defaults = VideoClip(timing: .init(startTime: 0), sourcePath: "")
    let editorStore: EditorStore
    let clipID: UUID
    let hasCamera: Bool
    let cameraAboveVideo: Bool
    let canvasAspect: Double

    private var clip: VideoClip? {
        editorStore.previewProject.timeline.videoClips.first { $0.id == clipID }
    }

    private func slider(_ title: String, _ keyPath: WritableKeyPath<VideoClip, Double>,
                        _ range: ClosedRange<Double>, _ format: EditorSliderValueFormat = .percent) -> some View {
        let id = clipID
        return timelineSlider(editorStore, title, range, resetValue: Self.defaults[keyPath: keyPath], format: format,
            get: { $0.videoClips.first { $0.id == id }?[keyPath: keyPath] ?? 0 },
            set: { timeline, value in
                guard let i = timeline.videoClips.firstIndex(where: { $0.id == id }) else { return }
                timeline.videoClips[i][keyPath: keyPath] = value
            })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: EditorInterfaceSpacing.sectionGap) {
            if let clip {
                EditorInspectorSection("布局", icon: .layout) {
                    HStack(spacing: 8) {
                        Button {
                            changeClip("铺满画布") { $0.fillCanvas(canvasAspect: canvasAspect) }
                        } label: { Text(appLocalized("铺满画布")).frame(maxWidth: .infinity) }
                        Button { place(width: 0.32, x: 0.78, y: 0.76) } label: { Text(appLocalized("缩为小窗")).frame(maxWidth: .infinity) }
                    }
                    .buttonStyle(.editorQuiet)
                    EditorTransactionalPositionPad(
                        editorStore: editorStore,
                        title: "画布位置",
                        point: pointBinding(\.position),
                        commandScope: .selection,
                        selection: .videoClip(clipID),
                        actionName: "移动视频",
                        onError: { editorStore.reportError?($0) }
                    )
                    slider("大小", \.width, 0.1...1.5)
                }
                EditorInspectorSection("蒙版", icon: .shape) {
                    EditorSegmentedControl(options: VideoMaskShape.allCases, title: { $0.rawValue },
                        selection: Binding(get: { clip.maskShape }, set: { shape in
                            changeClip("调整视频蒙版") { $0.maskShape = shape }
                        }))
                    if clip.maskShape == .rounded {
                        slider("圆角程度", \.maskCornerRadius, VideoClip.maskRadiusRange)
                    }
                    slider("取景缩放", \.contentScale, 1...4, .multiplier)
                    switch clip.framingAxes {
                    case (true, true):
                        let maskCornerFraction: Double = switch clip.maskShape {
                        case .rectangle: 0
                        case .rounded: clip.maskCornerRadius
                        case .circle: 0.5
                        }
                        EditorMaskFramingPad(
                            editorStore: editorStore,
                            previewImage: nil,
                            sourceAspectRatio: 1.0 / max(clip.aspect, 0.01),
                            maskAspectRatio: 1.0 / max(clip.aspect, 0.01),
                            maskCornerFraction: maskCornerFraction,
                            isMirrored: false,
                            position: pointBinding(\.contentPosition),
                            scale: Binding(
                                get: { self.clip?.contentScale ?? clip.contentScale },
                                set: { value in
                                    editorStore.updateInteraction { project in
                                        guard let i = project.timeline.videoClips.firstIndex(where: { $0.id == clipID }) else { return }
                                        project.timeline.videoClips[i].contentScale = min(max(value, 1), 4)
                                    }
                                }
                            ),
                            scaleRange: 1...4,
                            commandScope: .selection,
                            selection: .videoClip(clipID),
                            positionActionName: "调整蒙版内取景",
                            scaleActionName: "调整蒙版内缩放",
                            onReset: {
                                changeClip("重置蒙版内取景") {
                                    $0.contentPosition = NormalizedPoint(x: 0.5, y: 0.5)
                                    $0.contentScale = 1
                                }
                            },
                            onError: { editorStore.reportError?($0) }
                        )
                    case (true, false): slider("水平取景", \.contentPosition.x, 0...1)
                    case (false, true): slider("垂直取景", \.contentPosition.y, 0...1)
                    case (false, false): EmptyView()
                    }
                }
                if hasCamera {
                    EditorInspectorSection("叠放顺序", icon: .layers) {
                        EditorSegmentedControl(options: [false, true], title: { $0 ? "摄像头在上" : "视频在上" },
                            selection: Binding(get: { cameraAboveVideo }, set: { above in
                                do { try editorStore.setVideoCameraAbove(above, clipID: clipID) }
                                catch { editorStore.reportError?(error.localizedDescription) }
                            }))
                    }
                }
                EditorInspectorSection("外观", icon: .halfCircle) {
                    slider("不透明度", \.opacity, 0...1)
                    if clip.videoAudio?.detachedGroup == nil {
                        slider("音量", \.volume, 0...1)
                    } else {
                        Text(appLocalized("声音已分离到音频轨")).foregroundStyle(EditorTheme.secondaryText)
                    }
                }
                Button(role: .destructive) {
                    do { try editorStore.removeSelectedOverlay(actionName: "删除视频") }
                    catch { editorStore.reportError?(error.localizedDescription) }
                } label: { Text(appLocalized("删除视频")) }
                .buttonStyle(.editorDestructive)
            }
        }
    }

    private func changeClip(_ action: String, _ update: @escaping (inout VideoClip) -> Void) {
        commitTimelineEdit(editorStore, action: action) { timeline in
            guard let i = timeline.videoClips.firstIndex(where: { $0.id == clipID }) else { return }
            update(&timeline.videoClips[i])
        }
    }

    private func pointBinding(_ keyPath: WritableKeyPath<VideoClip, NormalizedPoint>) -> Binding<NormalizedPoint> {
        let id = clipID
        return Binding(
            get: { editorStore.previewProject.timeline.videoClips.first { $0.id == id }?[keyPath: keyPath] ?? NormalizedPoint(x: 0.5, y: 0.5) },
            set: { value in
                editorStore.updateInteraction { project in
                    guard let i = project.timeline.videoClips.firstIndex(where: { $0.id == id }) else { return }
                    project.timeline.videoClips[i][keyPath: keyPath] = value
                }
            }
        )
    }

    private func place(width: Double, x: Double, y: Double) {
        commitTimelineEdit(editorStore, action: "调整视频位置") { timeline in
            guard let i = timeline.videoClips.firstIndex(where: { $0.id == clipID }) else { return }
            timeline.videoClips[i].width = width
            timeline.videoClips[i].position = NormalizedPoint(x: x, y: y)
        }
    }
}

