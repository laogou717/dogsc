import RecorderCore
import SwiftUI

extension EditorGroupInspector {
    @ViewBuilder var primarySections: some View {
        let selected = batch.primary(in: project)
        if !selected.isEmpty {
            let defaults = CanvasStyle()
            EditorInspectorSection("画面", icon: .layout, detail: count(selected.count)) {
                slider("缩放", batch.scene(\.canvas.contentScale), 0.25...4, 1, .multiplier)
                slider("水平位置", batch.scene(\.canvas.contentPosition.x), 0...1, 0.5)
                slider("垂直位置", batch.scene(\.canvas.contentPosition.y), 0...1, 0.5)
                slider("边距", batch.scene(\.canvas.padding, framed: true), 0...360, defaults.padding, .points)
                slider("圆角", batch.scene(\.canvas.batchContentRadius, framed: true), 0...160, defaults.cornerRadius, .points)
                slider("描边", batch.scene(\.canvas.borderWidth, framed: true), 0...40, defaults.borderWidth, .points)
                slider("阴影", batch.scene(\.canvas.shadowStrength, framed: true), 0...1, defaults.shadowStrength)
                backgroundPicker
                slider("背景模糊", batch.scene(\.canvas.backgroundBlur, framed: true), 0...80, defaults.backgroundBlur, .points)
            }
            let recordings = selected.filter { $0.media == nil }
            if !recordings.isEmpty {
                EditorInspectorSection("光标", icon: .cursor, detail: count(recordings.count)) {
                    toggle("显示光标", batch.scene(\.cursor.isVisible, recordingsOnly: true))
                    let theme = batch.scene(\.cursor.assetID, recordingsOnly: true)
                    let themes = Set(theme.read(project))
                    CursorStyleGrid(assets: CursorAssetLibrary.availableAssets, selection: Binding(
                        get: { themes.count == 1 ? themes.first ?? .hidden : .hidden },
                        set: { id in
                            if set(theme, id, action: "调整光标样式") { AppPreferences.rememberCursorTheme(id) }
                        }))
                    slider("大小", batch.scene(\.cursor.size, recordingsOnly: true), 0.25...6, CursorStyle().size, .multiplier)
                    choice("移动手感", batch.scene(\.motion.cursor, recordingsOnly: true), [.smooth, .medium, .rapid]) {
                        appLocalized($0 == .none ? "线性" : $0.rawValue)
                    }
                    toggle("静止后隐藏", batch.scene(\.cursor.hideWhenIdle, recordingsOnly: true))
                    choice("点击动画", batch.scene(\.cursor.clickEffectStyle, recordingsOnly: true), CursorClickEffectStyle.allCases) {
                        appLocalized($0.displayName)
                    }
                    toggle("按下反馈", batch.scene(\.cursor.pressesOnClick, recordingsOnly: true))
                }
            }
        }
    }

    private var backgroundPicker: some View {
        let field = batch.scene(\.canvas.backgroundSource, framed: true)
        let values = field.read(project)
        let current = values.first.flatMap { first in values.allSatisfy { $0 == first } ? first : nil }
        return HStack {
            Text(appLocalized("背景")).font(EditorTypography.controlLabel).foregroundStyle(EditorTheme.secondaryText)
            Spacer()
            Menu {
                if let onChooseWallpaper {
                    Button(appLocalized("选择图片或视频…")) {
                        Task { @MainActor in
                            guard let source = await onChooseWallpaper() else { return }
                            set(field, source, action: "选择自定义壁纸")
                        }
                    }
                    Divider()
                }
                ForEach(BackgroundPatternPreset.allCases) { preset in
                    backgroundItem(.pattern(preset), field, current)
                }
                Divider()
                ForEach(DynamicBackgroundPreset.allCases) { preset in
                    backgroundItem(.dynamicFlow(preset), field, current)
                }
            } label: {
                Text(current?.inspectorSummary ?? "—").font(EditorTypography.controlLabel)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }.frame(minHeight: 28)
    }

    private func backgroundItem(_ source: BackgroundSource, _ field: EditorBatchField<BackgroundSource>,
                                _ current: BackgroundSource?) -> some View {
        Button { set(field, source, action: "背景") } label: {
            if source == current { Label(source.inspectorSummary, systemImage: "checkmark") }
            else { Text(source.inspectorSummary) }
        }
    }

    @ViewBuilder var soundSections: some View {
        let primary = batch.primary(in: project)
        if !primary.isEmpty {
            EditorInspectorSection("主轨声音", icon: .speaker, detail: count(primary.count)) {
                slider("系统声音", batch.audio(\.systemVolume, fallback: \.systemVolume), 0...1, project.audio.systemVolume)
                toggle("静音系统声音", batch.audio(\.isSystemMuted, fallback: \.isSystemMuted))
                slider("麦克风", batch.audio(\.microphoneVolume, fallback: \.microphoneVolume), 0...1, project.audio.microphoneVolume)
                toggle("静音麦克风", batch.audio(\.isMicrophoneMuted, fallback: \.isMicrophoneMuted))
            }
        }
        let sounds = batch.sounds.clips(in: timeline)
        if !sounds.isEmpty {
            EditorInspectorSection("音频", icon: .speaker, detail: count(sounds.count)) {
                slider("音量", batch.sounds.field(\.volume), 0...1, 1)
                slider("淡入", batch.sounds.fade(\.fadeIn), 0...5, 0, .seconds)
                slider("淡出", batch.sounds.fade(\.fadeOut), 0...5, 0, .seconds)
                toggle("静音", batch.sounds.field(\.isMuted))
                toggle("人声出现时降低音量", batch.sounds.field(\.ducksUnderSpeech))
            }
        }
    }
}

extension EditorGroupInspector {
    @ViewBuilder var overlaySections: some View {
        let stickers = batch.stickers.clips(in: timeline)
        let videos = batch.videos.clips(in: timeline)
        let total = stickers.count + videos.count + batch.animations.clips(in: timeline).count
        if total > 0 {
            EditorInspectorSection("画面叠加", icon: .stack, detail: count(total)) {
                slider("大小", batch.visualWidth, (videos.isEmpty ? 0.02 : 0.1)...1.5, 1)
                slider("水平位置", batch.visualX, 0...1, 0.5)
                slider("垂直位置", batch.visualY, 0...1, 0.5)
                slider("不透明度", batch.visualOpacity, 0...1, 1)
            }
        }
        if !videos.isEmpty {
            EditorInspectorSection("视频", icon: .film, detail: count(videos.count)) {
                slider("取景缩放", batch.videos.field(\.contentScale), 1...4, 1, .multiplier)
                slider("圆角", batch.videos.field(\.maskCornerRadius), VideoClip.maskRadiusRange, VideoClip.defaultMaskRadius)
                slider("音量", batch.videos.field(\.volume), 0...1, 1)
            }
        }
        if !stickers.isEmpty {
            EditorInspectorSection("贴图", icon: .halfCircle, detail: count(stickers.count)) {
                slider("旋转", batch.stickers.field(\.rotationDegrees), -180...180, 0, .degrees)
                slider("阴影", batch.stickers.field(\.shadowOpacity), 0...1, StickerClip.inspectorDefaults.shadowOpacity)
                slider("圆角", batch.stickers.field(\.cornerRadius), 0...160, 0, .points)
                slider("描边", batch.stickers.field(\.borderWidth), 0...40, 0, .points)
            }
        }
        let regions = batch.mosaics.clips(in: timeline)
        if !regions.isEmpty {
            EditorInspectorSection("柔化与突出", icon: .regionBlur, detail: count(regions.count)) {
                slider("强度", batch.mosaics.field(\.intensity), 0...1, MosaicClip.inspectorDefaults.intensity)
                slider("圆角", batch.mosaics.field(\.cornerRadius), 0...0.5, MosaicClip.inspectorDefaults.cornerRadius)
                if regions.allSatisfy({ $0.style == .spotlight }) {
                    slider("四周暗度", batch.mosaics.field(\.spotlightDimming), 0...1, MosaicClip.inspectorDefaults.spotlightDimming)
                }
                choice("淡入淡出", batch.mosaics.field(\.transitionStyle), MosaicTransitionStyle.allCases) {
                    switch $0 {
                    case .none: appLocalized("无")
                    case .linear: appLocalized("线性")
                    case .smooth: appLocalized("平滑")
                    }
                }
            }
        }
    }

    func choice<V: Hashable>(_ title: String, _ field: EditorBatchField<V>, _ options: [V],
                             label: @escaping (V) -> String) -> some View {
        let values = Set(field.read(project))
        return HStack {
            Text(appLocalized(title)).font(EditorTypography.controlLabel).foregroundStyle(EditorTheme.secondaryText)
            Spacer()
            Menu {
                ForEach(options, id: \.self) { option in
                    Button { set(field, option, action: title) } label: {
                        if values == [option] { Label(label(option), systemImage: "checkmark") }
                        else { Text(label(option)) }
                    }
                }
            } label: {
                Text(values.count == 1 ? values.first.map(label) ?? "—" : "—")
                    .font(EditorTypography.controlLabel)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }.frame(minHeight: 28)
    }
}

extension EditorGroupInspector {
    @ViewBuilder var motionSections: some View {
        let zooms = batch.zooms.clips(in: timeline)
        if !zooms.isEmpty {
            EditorInspectorSection("缩放", icon: .zoom, detail: count(zooms.count)) {
                slider("缩放倍率", batch.zooms.field(\.scale), 1...6, 1.5, .multiplier)
                if zooms.allSatisfy({ $0.target == .recording }) {
                    choice("焦点", batch.zooms.field(\.origin), [.automatic, .manual]) {
                        appLocalized($0 == .automatic ? "自动跟随" : "手动定位")
                    }
                }
                slider("水平位置", batch.zooms.field(\.batchFocus.x), 0...1, 0.5)
                slider("垂直位置", batch.zooms.field(\.batchFocus.y), 0...1, 0.5)
                choice("缩放曲线", batch.zooms.field(\.easing), ZoomEasingPreset.allCases) { appLocalized($0.rawValue) }
            }
        }
        let screens = batch.screens.clips(in: timeline)
        if !screens.isEmpty {
            EditorInspectorSection("屏幕 3D", icon: .move, detail: count(screens.count)) {
                slider("目标大小", batch.screens.field(\.target.scale), 0.25...4, 1, .multiplier)
                slider("旋转 X", batch.screens.field(\.target.rotationX), -75...75, 0, .degrees)
                slider("旋转 Y", batch.screens.field(\.target.rotationY), -75...75, 0, .degrees)
                slider("旋转 Z", batch.screens.field(\.target.rotationZ), -180...180, 0, .degrees)
                slider("透视", batch.screens.field(\.target.perspective), 0...2, 1, .decimal2)
                choice("过渡曲线", batch.screens.field(\.timing.easing), ZoomEasingPreset.allCases) { appLocalized($0.rawValue) }
            }
        }
        let cameras = batch.cameras.clips(in: timeline)
        if !cameras.isEmpty {
            EditorInspectorSection("摄像头运动", icon: .camera, detail: count(cameras.count)) {
                slider("大小", batch.cameras.field(\.target.size), 0.05...1, 0.25)
                slider("不透明度", batch.cameras.field(\.target.opacity), 0...1, 1)
                slider("圆角", batch.cameras.field(\.target.roundness), 0...1, 0)
                choice("过渡曲线", batch.cameras.field(\.timing.easing), ZoomEasingPreset.allCases) { appLocalized($0.rawValue) }
            }
        }
        let effects = batch.effects.clips(in: timeline)
        if !effects.isEmpty {
            EditorInspectorSection("画面效果", icon: .lens, detail: count(effects.count)) {
                toggle("景深虚化", batch.lens(\.usesDiagonalFocus))
                slider("虚化强度", batch.lens(\.depth), 0...1, 0.55)
                toggle("暗角", batch.lens(\.vignetteEnabled))
                slider("暗角强度", batch.lens(\.vignetteStrength), 0...1, 0.3)
                choice("镜头质感", batch.lens(\.texture), LensTexture.allCases) { $0.label }
                slider("质感强度", batch.lens(\.textureStrength), 0...1, 0.55)
            }
        }
    }
}
