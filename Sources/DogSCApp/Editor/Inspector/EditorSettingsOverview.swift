import RecorderCore
import SwiftUI

/// A flat insert can be moved and tinted but cannot display a background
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
        case .layout, .sound: true
        case .opening, .motion: false
        }
    }
}

/// Only tools with a dedicated editing surface push a page. The canvas
/// itself and clip controls keep their own state when navigating back.
enum EditorSettingsPage: String, CaseIterable, Identifiable {
    case background, layout, mockup, cursor, camera, sound, opening, motion

    var id: String { rawValue }

    var title: String {
        switch self {
        case .background: "背景"
        case .layout: "位置与大小"
        case .mockup: "样机外框"
        case .cursor: "光标"
        case .camera: "摄像头"
        case .sound: "声音"
        case .opening: "开场"
        case .motion: "运镜参数"
        }
    }

    var tab: InspectorTab {
        switch self {
        case .background, .layout, .mockup: .frame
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
        case .layout: .move
        case .mockup: .display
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

/// A single press/return anchor for the background well, frame tools
/// and detail rows. The title moves from the point the user actually hit.
struct InspectorPageButton<Label: View>: View {
    let page: EditorSettingsPage
    let value: String
    let locations: InspectorRowLocations
    let open: (EditorSettingsPage) -> Void
    @ViewBuilder var label: () -> Label

    var body: some View {
        Button {
            locations.press(page, down: false)
            locations.tapped = page
            open(page)
        } label: {
            label()
                .contentShape(Rectangle())
                .onGeometryChange(for: CGPoint.self) { proxy in
                    let rect = proxy.frame(in: .named(InspectorRowLocations.space))
                    return CGPoint(x: rect.minX, y: rect.midY)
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

/// Use the same paint as the background browser. An imported asset gets
/// a type glyph so scrolling this panel never opens a movie or reads a file.
struct CanvasBackgroundWell: View {
    let source: BackgroundSource
    let locations: InspectorRowLocations
    let open: (EditorSettingsPage) -> Void

    static func title(for source: BackgroundSource) -> String {
        switch source {
        case let .pattern(preset): appLocalized(preset.displayName)
        case let .dynamicFlow(preset): appLocalized(preset.displayName)
        case .projectImage, .systemImage: appLocalized("图片")
        case .projectVideo, .systemVideo: appLocalized("动态壁纸")
        }
    }

    private var name: String { Self.title(for: source) }

    @ViewBuilder private var swatch: some View {
        switch source {
        case let .pattern(preset): PatternMiniatureView(preset: preset)
        case let .dynamicFlow(preset): DynamicFlowMiniatureView(preset: preset).allowsHitTesting(false)
        case .projectImage, .systemImage: AppLineIcon(kind: .image, size: 15)
        case .projectVideo, .systemVideo: AppLineIcon(kind: .film, size: 15)
        }
    }

    var body: some View {
        InspectorPageButton(page: .background, value: name, locations: locations, open: open) {
            HStack(spacing: 8) {
                Text(appLocalized("背景")).foregroundStyle(EditorTheme.bodyText)
                Spacer(minLength: 0)
                HStack(spacing: 7) {
                    swatch.frame(width: 16, height: 16).clipShape(Circle())
                        .overlay { Circle().strokeBorder(EditorTheme.hairline, lineWidth: 0.5) }
                    Text(name).lineLimit(1)
                    AppLineIcon(kind: .chevron, size: 11).foregroundStyle(EditorTheme.secondaryText)
                }
                .padding(.horizontal, 9)
                .frame(height: 28)
                .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .font(EditorTypography.controlLabel)
            .foregroundStyle(EditorTheme.primaryText)
            .padding(.horizontal, 6)
            .frame(minHeight: 30)
        }
        .padding(.horizontal, -6)
    }
}

struct CanvasFrameTools: View {
    let canvas: CanvasStyle
    let showsFrame: Bool
    let locations: InspectorRowLocations
    let open: (EditorSettingsPage) -> Void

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
        HStack(spacing: 8) {
            tool(.layout, value: "\(Int((canvas.contentScale * 100).rounded()))%",
                 active: canvas.contentScale != 1 || canvas.contentPosition != NormalizedPoint(x: 0.5, y: 0.5))
            if showsFrame {
                tool(.mockup, value: frameName, active: canvas.screenFrame != .none)
            }
        }
    }

    private func tool(_ page: EditorSettingsPage, value: String, active: Bool) -> some View {
        InspectorPageButton(page: page, value: value, locations: locations, open: open) {
            HStack(spacing: 4) {
                AppLineIcon(kind: page.icon, size: 15)
                Text(appLocalized(page.title))
                    .font(EditorTypography.controlLabel)
                    .lineLimit(1)
                    .minimumScaleFactor(0.86)
                Spacer(minLength: 0)
                AppLineIcon(kind: .chevron, size: 11).foregroundStyle(EditorTheme.secondaryText)
            }
            .foregroundStyle(active ? EditorTheme.focus : EditorTheme.bodyText)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 31)
            .background(active ? EditorTheme.selectionWash : EditorTheme.controlWell,
                        in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
        }
        .help(appLocalized(page.title) + " · " + value)
    }
}

/// Keep the controls anchored to the bottom, outside the canvas scroll view.
/// Opening a drawer never pushes an inspector page or changes the selection.
struct InspectorProgrammeLinks<Audio: View, Opening: View>: View {
    let audio: String?
    let opening: String
    @Binding var request: EditorSettingsPage?
    @ViewBuilder let audioRows: () -> Audio
    @ViewBuilder let openingRows: () -> Opening
    @State private var localPanel: EditorSettingsPage?
    private var expanded: EditorSettingsPage? {
        request == .sound ? .sound : localPanel
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            if let expanded {
                Group {
                    if expanded == .sound, audio != nil {
                        audioRows()
                    } else if expanded == .opening {
                        openingRows()
                    }
                }
                .padding(.top, 10)
                .padding(.bottom, 4)
                .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(y: 4)))
            }
            HStack(spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    Text(appLocalized("全片")).fixedSize()
                    Text(appLocalized("项目")).fixedSize()
                }
                .font(EditorTypography.caption)
                .foregroundStyle(EditorTheme.secondaryText)
                .frame(maxWidth: 48, alignment: .leading)
                if let audio { link(.sound, value: audio) }
                link(.opening, value: opening)
            }
            .padding(.vertical, 8)
            .background(EditorTheme.panelSurface)
        }
        .padding(.horizontal, EditorInterfaceSpacing.inspectorInset)
        .background(EditorTheme.panelSurface)
        .overlay(alignment: .top) { Rectangle().fill(EditorTheme.hairline).frame(height: 1) }
        .clipped()
        .onChange(of: audio == nil) { _, missing in
            if missing && localPanel == .sound { localPanel = nil }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(appLocalized("全片"))
    }

    private func link(_ page: EditorSettingsPage, value: String) -> some View {
        let active = expanded == page
        return Button {
            withAnimation(reduceMotion ? nil : SpringMotion.snappy) {
                if request == .sound { request = nil }
                localPanel = active ? nil : page
            }
        } label: {
            HStack(spacing: 5) {
                AppLineIcon(kind: page.icon, size: 15)
                Text(appLocalized(page.title)).font(EditorTypography.controlLabel)
                    .lineLimit(1).minimumScaleFactor(0.84).layoutPriority(1)
                Spacer(minLength: 0)
                ViewThatFits(in: .horizontal) {
                    Text(value).font(EditorTypography.caption).fixedSize()
                    Color.clear.frame(width: 0, height: 0)
                }
                .foregroundStyle(active ? EditorTheme.focus : EditorTheme.secondaryText)
                AppLineIcon(kind: .chevronUp, size: 11)
                    .rotationEffect(.degrees(active ? 180 : 0))
                    .foregroundStyle(active ? EditorTheme.focus : EditorTheme.tertiaryText)
            }
            .foregroundStyle(active ? EditorTheme.focus : EditorTheme.bodyText)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 32)
            .background(active ? EditorTheme.selectionWash : EditorTheme.controlWell,
                        in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.editorToolbarPress)
        .accessibilityLabel(appLocalized(page.title))
        .accessibilityValue(value)
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("editor.programme.\(page.rawValue)")
        .help(appLocalized(active ? "收起" : "展开") + " · " + appLocalized(page.title) + " · " + value)
    }
}

struct InspectorDetailRow: View {
    let page: EditorSettingsPage
    let value: String
    let locations: InspectorRowLocations
    let open: (EditorSettingsPage) -> Void

    var body: some View {
        InspectorPageButton(page: page, value: value, locations: locations, open: open) {
            HStack(spacing: 8) {
                AppLineIcon(kind: page.icon, size: 16)
                Text(appLocalized(page.title))
                    .font(.appUI(size: 13, weight: .medium))
                    .foregroundStyle(EditorTheme.primaryText)
                    .lineLimit(1)
                    .layoutPriority(1)
                Spacer(minLength: 4)
                Text(value).font(EditorTypography.controlLabel).lineLimit(1)
                AppLineIcon(kind: .chevron, size: 12).foregroundStyle(EditorTheme.tertiaryText)
            }
            .foregroundStyle(EditorTheme.secondaryText)
            .padding(.horizontal, 6)
            .frame(minHeight: 34)
        }
        .padding(.horizontal, -6)
    }
}

extension EditorInspectorView {
    var cursorSummary: String {
        let cursor = editorStore.sceneEditingPreviewProject.cursorStyle
        let name = cursorAssets.first(where: { $0.id == cursor.assetID })?.displayName ?? "系统"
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
        return parts.joined(separator: " · ")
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
