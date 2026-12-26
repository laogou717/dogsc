import RecorderCore
import SwiftUI

/// A flat insert can be moved and resized but cannot display a background
/// or device frame. Use the same capabilities when selecting a neighbour
/// while a detail page is open as when opening the canvas directly.
struct EditorClipCanvasTools {
    let offersFrameChoice: Bool
    let hasFrame: Bool
    let hasPointer: Bool
    let hasCamera: Bool

    init(segment: RecordingSegment, project: RecorderProject) {
        offersFrameChoice = segment.media != nil && segment.media?.imagePath == nil
        hasFrame = !offersFrameChoice || segment.media?.usesFrameStyle == true
        let source = segment.media == nil ? project.source(segment.sourceID ?? RecordingSource.primaryID) : nil
        hasPointer = source?.media.pointerEvents != nil
        hasCamera = source?.media.camera != nil
    }

    func supports(_ page: EditorSettingsPage) -> Bool {
        switch page {
        case .mockup, .background: hasFrame
        case .camera: hasCamera
        case .cursor: hasPointer
        case .layout, .sound, .screenEffects: true
        case .opening, .motion: false
        }
    }
}

/// Only tools with a dedicated editing surface push a page. The canvas
/// itself and clip controls keep their own state when navigating back.
enum EditorSettingsPage: String, CaseIterable, Identifiable {
    case background, layout, mockup, cursor, camera, sound, opening, motion, screenEffects

    var id: String { rawValue }

    var title: String {
        switch self {
        case .background: "背景"
        case .layout: "布局"
        case .mockup: "样机"
        case .cursor: "光标"
        case .camera: "摄像头"
        case .sound: "声音"
        case .opening: "开场"
        case .motion: "运镜"
        case .screenEffects: "画面效果"
        }
    }

    var tab: InspectorTab {
        switch self {
        case .background, .layout, .mockup, .screenEffects: .frame
        case .cursor: .cursor
        case .camera: .camera
        case .sound: .audio
        case .opening: .opening
        case .motion: .zoom
        }
    }

    var frameTab: FrameInspectorTab? {
        switch self {
        case .background: .background
        case .layout: .layout
        case .mockup: .mockup
        default: nil
        }
    }

    var icon: AppLineIcon.Kind {
        switch self {
        case .background: .layers
        case .layout: .layout
        case .mockup: .display
        case .screenEffects: .lens
        case .cursor: .cursor
        case .camera: .camera
        case .sound: .speaker
        case .opening: .opening
        case .motion: .zoom
        }
    }

    static func page(for tab: InspectorTab, frame: FrameInspectorTab) -> EditorSettingsPage {
        switch tab {
        case .frame:
            switch frame {
            case .background: .background
            case .layout: .layout
            case .mockup: .mockup
            }
        case .opening: .opening
        case .zoom: .motion
        case .cursor: .cursor
        case .camera: .camera
        case .audio: .sound
        }
    }
}

enum EditorInspectorStackLevel: Equatable {
    case overview, settings, object
}

/// Anchor the navigation transition to the selected row's title.
struct InspectorPageButton<Label: View>: View {
    let page: EditorSettingsPage
    let value: String
    let locations: InspectorRowLocations
    let open: (EditorSettingsPage) -> Void
    var titleInset: CGFloat = 0
    @ViewBuilder var label: () -> Label

    var body: some View {
        Button {
            locations.press(page, down: false)
            locations.tapped = page
            open(page)
        } label: {
            label()
                .contentShape(Rectangle())
                .onGeometryChange(for: CGPoint.self) { [titleInset] proxy in
                    let rect = proxy.frame(in: .named(InspectorRowLocations.space))
                    return CGPoint(x: rect.minX + titleInset, y: rect.midY)
                } action: { point in
                    locations.centers[page] = point
                }
        }
        .buttonStyle(InspectorRowPressStyle(page: page, locations: locations))
        .accessibilityLabel(appLocalized(page.title))
        .accessibilityValue(value)
        .accessibilityIdentifier("editor.settings.\(page.rawValue)")
    }
}

struct InspectorDetailRow: View {
    let page: EditorSettingsPage
    let value: String
    let locations: InspectorRowLocations
    let open: (EditorSettingsPage) -> Void
    var body: some View {
        InspectorPageButton(page: page, value: value, locations: locations, open: open, titleInset: 8 + 16 + 10) {
            InspectorRowLabel(title: page.title, icon: page.icon, value: value)
        }
        .padding(.horizontal, -8)
    }
}

private struct InspectorRowLabel: View {
    let title: String
    let icon: AppLineIcon.Kind
    let value: String
    var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 10) {
            AppLineIcon(kind: icon, size: 16)
            Text(appLocalized(title))
                .font(.appUI(size: 13.5, weight: .medium))
                .foregroundStyle(expanded ? EditorTheme.focus : EditorTheme.primaryText)
                .lineLimit(1).layoutPriority(1)
            Spacer(minLength: 8)
            Text(value).font(.appUI(size: 12.5)).lineLimit(1)
            AppLineIcon(kind: .chevron, size: 12)
                .foregroundStyle(hovered || expanded ? EditorTheme.focus : EditorTheme.tertiaryText)
                .rotationEffect(.degrees(expanded ? 90 : 0))
                .offset(x: hovered && !reduceMotion && !expanded ? 2 : 0)
                .animation(reduceMotion ? nil : SpringMotion.snappy, value: hovered)
        }
        .foregroundStyle(EditorTheme.secondaryText)
        .padding(.horizontal, 8)
        .frame(minHeight: 34)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }
}

/// Keep the standard toolbar hit target, keyboard handling and press wash.
/// Preparing the destination never changes selection or sends an edit.
private struct InspectorRowPressStyle: ButtonStyle {
    let page: EditorSettingsPage
    let locations: InspectorRowLocations

    func makeBody(configuration: Configuration) -> some View {
        EditorToolbarPressButtonStyle(cornerRadius: 8).makeBody(configuration: configuration)
            .onChange(of: configuration.isPressed) { _, down in
                locations.press(page, down: down)
            }
            .onDisappear { locations.press(page, down: false) }
    }
}

enum InspectorInlineSection: String, Hashable {
    case layout, keyboard, sound, opening
    var destination: EditorSettingsPage? {
        switch self {
        case .layout: .layout
        case .sound: .sound
        case .opening: .opening
        case .keyboard: nil
        }
    }
    var title: String { destination?.title ?? "按键" }
    var icon: AppLineIcon.Kind { destination?.icon ?? .keyboard }
}

struct CanvasFrameTools<LayoutControls: View>: View {
    let canvas: CanvasStyle
    let showsFrame: Bool
    let locations: InspectorRowLocations
    let open: (EditorSettingsPage) -> Void

    @Binding var request: EditorSettingsPage?
    @Binding var expandedPanels: Set<InspectorInlineSection>
    let resetPlacement: () -> Void
    @ViewBuilder let layoutControls: () -> LayoutControls

    private var frameName: String {
        switch canvas.screenFrame {
        case .none: appLocalized("无边框")
        case .windowLight, .windowDark: appLocalized("macOS 窗口")
        case .browserLight, .browserDark: appLocalized("浏览器")
        case .devicePhone, .devicePhonePortrait, .devicePhoneLandscape: "iPhone"
        case .deviceTablet, .deviceTabletPortrait, .deviceTabletLandscape: "iPad"
        }
    }

    var body: some View {
        let radius = canvas.screenFrame == .none ? canvas.cornerRadius
            : canvas.screenFrameContentCornerRadius ?? canvas.screenFrame.defaultContentCornerRadius
        let layout = showsFrame
            ? String(format: appLocalized("边距 %lld · 圆角 %lld"), Int64(canvas.padding.rounded()), Int64(radius.rounded()))
            : "\(Int((canvas.contentScale * 100).rounded()))%"
        InspectorInlineGroup(page: .layout, value: layout, request: $request,
                             expandedPanels: $expandedPanels, resetPlacement: resetPlacement,
                             placementIsDefault: canvas.contentScale == 1 && canvas.contentPosition == .init(x: 0.5, y: 0.5),
                             controls: layoutControls)
        if showsFrame {
            InspectorDetailRow(page: .mockup, value: frameName, locations: locations, open: open)
        }
    }
}

/// Whole-programme controls use the same row rhythm as the scene tools.
/// Keep short adjustments inline, with the full opening editor a tap away.
struct InspectorProgrammeLinks<Keyboard: View, Audio: View, Opening: View>: View {
    let audio: String?
    let opening: String
    @Binding var request: EditorSettingsPage?
    @Binding var expandedPanels: Set<InspectorInlineSection>
    let keyboard: String
    let keyboardRevealID: UUID
    let onToggleKeyboard: (Bool) -> Void
    @ViewBuilder let keyboardRows: () -> Keyboard
    @ViewBuilder let audioRows: () -> Audio
    @ViewBuilder let openingRows: () -> Opening

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(appLocalized("全片"))
                .font(.appUI(size: 12, weight: .medium))
                .foregroundStyle(EditorTheme.secondaryText)
                .padding(.bottom, 6)
                .accessibilityAddTraits(.isHeader)
            InspectorInlineGroup(page: .keyboard, value: keyboard, request: $request,
                                 expandedPanels: $expandedPanels, onToggle: onToggleKeyboard, controls: keyboardRows)
                .id(keyboardRevealID)
            if let audio { link(.sound, value: audio, controls: audioRows) }
            link(.opening, value: opening, controls: openingRows)
        }
        .onChange(of: audio == nil) { _, missing in
            if missing { expandedPanels.remove(.sound) }
        }
    }

    private func link(_ page: InspectorInlineSection, value: String, @ViewBuilder controls: @escaping () -> some View) -> some View {
        InspectorInlineGroup(page: page, value: value, request: $request,
                             expandedPanels: $expandedPanels, controls: controls)
    }
}

/// Canvas and audio-track shortcuts can reveal a group without closing any
/// of the controls the user already has open in this window.
private struct InspectorInlineGroup<Controls: View>: View {
    let page: InspectorInlineSection
    let value: String
    @Binding var request: EditorSettingsPage?
    @Binding var expandedPanels: Set<InspectorInlineSection>
    var resetPlacement: (() -> Void)? = nil
    var placementIsDefault = false
    var onToggle: ((Bool) -> Void)? = nil
    @ViewBuilder let controls: () -> Controls
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let active = (request != nil && request == page.destination) || expandedPanels.contains(page)
        return VStack(spacing: 6) {
            Button {
                withAnimation(reduceMotion || active ? nil : SpringMotion.snappy) {
                    if request != nil, request == page.destination { request = nil }
                    if active { expandedPanels.remove(page) }
                    else { expandedPanels.insert(page) }
                }
                onToggle?(!active)
            } label: {
                InspectorRowLabel(title: page.title, icon: page.icon, value: active && resetPlacement != nil ? "" : value, expanded: active)
            }
            .buttonStyle(.editorToolbarPress)
            .padding(.horizontal, -8)
            .accessibilityLabel(appLocalized(page.title))
            .accessibilityValue(value)
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityIdentifier(page == .layout ? "editor.settings.layout" : "editor.programme.\(page.rawValue)")
            .help(appLocalized(active ? "收起" : "展开") + " · " + appLocalized(page.title) + " · " + value)
            .overlay(alignment: .trailing) {
                if active, let resetPlacement {
                    Button(action: resetPlacement) {
                        HStack(spacing: 4) {
                            AppLineIcon(kind: .undo, size: 12)
                            Text(appLocalized("恢复位置与大小")).font(.appUI(size: 12))
                        }
                        .padding(.horizontal, 6).frame(height: 26).contentShape(Rectangle())
                    }
                    .buttonStyle(.editorToolbarPress)
                    .foregroundStyle(placementIsDefault ? EditorTheme.bodyText : EditorTheme.focus)
                    .disabled(placementIsDefault)
                    .accessibilityIdentifier("editor.layout.resetPlacement")
                    .padding(.trailing, 21)
                }
            }
            if active {
                controls()
                    .padding(.bottom, 5)
                    .transition(.asymmetric(insertion: .opacity, removal: .identity))
            }
        }
        .onChange(of: request, initial: true) { _, value in
            if value != nil, value == page.destination { expandedPanels.insert(page) }
        }
        .appRevealWhenExpanded(active)
    }
}

extension BackgroundSource {
    var inspectorSummary: String {
        switch self {
        case let .pattern(preset): appLocalized(preset.displayName)
        case let .dynamicFlow(preset): appLocalized(preset.displayName)
        case .projectImage, .systemImage: appLocalized("图片")
        case .projectVideo, .systemVideo: appLocalized("动态壁纸")
        }
    }

}

extension EditorInspectorView {
    var backgroundSummary: String { screenAppearanceCanvas.backgroundSource.inspectorSummary }

    var motionSummary: String {
        let project = editorStore.previewProject
        var parts: [String] = []
        let zoom = project.zoomAnimations.count
        let motion = project.timeline.screenMotionClips.count
        if zoom > 0 { parts.append(String(format: appLocalized("缩放 %lld 处"), Int64(zoom))) }
        if motion > 0 { parts.append(String(format: appLocalized("3D %lld 处"), Int64(motion))) }
        return parts.isEmpty ? appLocalized("无") : parts.joined(separator: " · ")
    }

    var cursorSummary: String {
        let cursor = editorStore.sceneEditingPreviewProject.cursorStyle
        let name = CursorAssetLibrary.resolvedAsset(for: cursor.assetID)?.displayName ?? "系统"
        return cursor.assetID == .hidden
            ? appLocalized("隐藏")
            : String(format: appLocalized("%@ · %@ 倍"), appLocalized(name), Self.number(cursor.size))
    }

    var cameraSummary: String {
        let camera = editorStore.sceneEditingPreviewProject.camera
        return camera.isHidden
            ? appLocalized("已隐藏")
            : String(format: appLocalized("%@ · %lld%%"), appLocalized(camera.shape.rawValue), Int64((camera.size * 100).rounded()))
    }

    var programmeAudioSummary: String {
        let audio = editorStore.previewProject.audio
        var parts: [String] = []
        if projectHasSystemAudio {
            parts.append(audio.isSystemMuted ? appLocalized("系统静音") : "\(Int((audio.systemVolume * 100).rounded()))%")
        }
        if projectHasMicrophoneAudio {
            parts.append(audio.isMicrophoneMuted ? appLocalized("麦克风静音") : "\(Int((audio.microphoneVolume * 100).rounded()))%")
        }
        if audio.matchExportLoudness { parts.append("−16 LUFS") }
        return parts.isEmpty ? appLocalized("音效与响度") : parts.joined(separator: " · ")
    }

    var openingSummary: String {
        let opening = editorStore.previewProject.openingSequence
        return opening.isEnabled
            ? String(format: appLocalized("%@ · %@ 秒"), appLocalized(opening.preset.rawValue), Self.number(opening.duration))
            : appLocalized("未启用")
    }

    static func number(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        return rounded == rounded.rounded() ? String(format: "%.0f", rounded) : String(format: "%.1f", rounded)
    }
}

/// A small set of output formats, with exact custom dimensions and all
/// orientations still available beside the monitor.
struct ProgrammeAspectStrip: View {
    let ratio: CanvasAspectRatio
    let custom: CanvasCustomAspectRatio
    let change: (CanvasAspectRatio, CanvasCustomAspectRatio?) -> Void
    @Namespace private var motion

    // The sample's 12:5 is deliberately distinct from an authored 2.39:1
    // cinema project. Show uncommon active shapes in the same trailing slot.
    static let wide = CanvasCustomAspectRatio(width: 2.4, height: 1)

    var choices: [CanvasAspectRatio] {
        let base: [CanvasAspectRatio] = [.adaptive, .landscape, .portrait, .square, .standard]
        return base + [base.contains(ratio) ? .custom : ratio]
    }

    private var customChoice: CanvasCustomAspectRatio { ratio == .custom ? custom : Self.wide }

    func title(for item: CanvasAspectRatio) -> String {
        guard item == .custom else { return appLocalized(item.rawValue) }
        let pair = customChoice
        if abs(pair.value - Self.wide.value) < 1e-9 { return "2.4:1" }
        let label = String(format: "%g:%g", pair.width, pair.height)
        return label.count <= 6 ? label : appLocalized("自定义")
    }

    private func shape(_ item: CanvasAspectRatio) -> CGSize {
        switch item {
        case .portrait, .standardPortrait, .cinemaPortrait: .init(width: 10, height: 16)
        case .square: .init(width: 15, height: 15)
        case .landscape: .init(width: 22, height: 12)
        case .cinema: .init(width: 24, height: 10)
        case .custom: .init(width: min(24, 16 * customChoice.value),
                            height: min(16, 24 / customChoice.value))
        default: .init(width: 18, height: 14)
        }
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(choices) { item in
                let selected = ratio == item
                Button {
                    if !selected { change(item, item == .custom ? Self.wide : nil) }
                } label: {
                    VStack(spacing: 3) {
                        Group {
                            if item == .adaptive {
                                AppLineIcon(kind: .expand, size: 16)
                            } else {
                                let size = shape(item)
                                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                    .strokeBorder(lineWidth: selected ? 1.7 : 1.25)
                                    .frame(width: size.width, height: size.height)
                            }
                        }
                        .frame(height: 18)
                        .foregroundStyle(selected ? EditorTheme.focus : EditorTheme.secondaryText)
                        Text(title(for: item))
                            .font(.appUI(size: 10.5, weight: .medium))
                            .lineLimit(1).minimumScaleFactor(0.82)
                    }
                    .foregroundStyle(EditorTheme.primaryText)
                    .frame(maxWidth: .infinity, minHeight: 42)
                    .background {
                        if selected {
                            EditorRaisedThumb(shape: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                .matchedGeometryEffect(id: "selection", in: motion)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title(for: item))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .animation(SpringMotion.snappy, value: ratio)
        .padding(3)
        .background(EditorTheme.inset, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(appLocalized("全片画布比例"))
        .help(appLocalized("设置全片画布比例，更多比例在监视器进度条下方"))
    }
}
