import RecorderCore
import SwiftUI

struct TitleWorkshopInspector: View {
    @Bindable var model: TitleWorkshopModel
    @FocusState private var focus: String?

    var body: some View {
        VStack(spacing: 0) {
            EditorSegmentedControl(options: [false, true], title: { sound in
                sound ? "音效" : model.selected == nil ? "标题" : "图层"
            }, selection: $model.showSound)
            .padding(.horizontal, 16).padding(.vertical, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if model.showSound {
                        soundPanel
                    } else if let layer = model.selectedLayer {
                        layerPanel(layer).id(layer.id)
                    } else if let motion = model.motion, let design = motion.design {
                        scenePanel(motion, design)
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 20).padding(.top, 2)
            }
            .id(model.showSound ? "sound" : model.selected?.uuidString ?? "main")
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)
        }
        .font(EditorTypography.controlLabel)
        .onChange(of: model.textFocus, initial: true) { _, next in
            if let next { Task { @MainActor in await Task.yield(); focus = next } }
        }
        .onChange(of: focus) { _, next in model.textFocus = next }
    }

    @ViewBuilder private func scenePanel(_ part: TitleTemplate.Motion, _ design: TitleDesign) -> some View {
        if !model.isOccurrence {
            section("插入方式", icon: .layers) {
                EditorSegmentedControl(options: [false, true], title: { $0 ? "主轨插入" : "叠加画面" },
                    selection: Binding(get: { part.primary }, set: { onMain in
                        model.modify { $0 = try $0.placedOnMain(onMain) }
                    }))
                let floor = design.scene?.definition.duration ?? 0.25
                let minLength = min(part.clip.timing.duration, max(0.15, (floor - part.clip.timeOffset) / part.clip.playbackRate))
                number("时长", value: .init(get: { part.clip.timing.duration }, set: { seconds in
                    model.modify("duration") { $0.motions[0].resize(to: seconds) }
                }), range: minLength...max(15, part.clip.timing.duration), reset: max(minLength, design.scene == nil ? 3 : floor),
                    format: .seconds, inputLimit: 600)
                if design.scene != nil {
                    hint("延长时保留原有的进出场节奏。")
                }
            }
            rule
        }
        if let scene = design.scene {
            section(scene.definition.name, icon: .text) {
                ForEach(scene.definition.fields) { field in
                    textField(field.name, key: field.name, text: model.sceneField(field), limit: field.limit)
                }
                menu("字体", value: design.style.font?.title ?? "原始字体", items: [
                    .action("原始字体", isOn: design.style.font == nil) {
                        model.modify { $0.motions[0].design?.style.font = nil }
                    }
                ] + TitleDesign.Font.allCases.map { font in
                    .action(font.title, isOn: design.style.font == font) {
                        model.modify { $0.motions[0].design?.style.font = font }
                    }
                })
                overrideColor("文字颜色", field: \.textColor)
            }
            if scene.hasPicture {
                rule
                section(scene.hasPhotograph ? "画面来源" : "图像", icon: .image) {
                    if scene == .tapThree || scene == .holdThree {
                        ForEach(["0", "1", "2"], id: \.self) { n in
                            picture(n == "0" ? "点赞" : n == "1" ? "投币" : "收藏", key: design.style.badges[n], slot: .badge(n))
                        }
                    } else {
                        picture(scene.hasPhotograph ? "背景图片" : scene.avatarSlot ? "头像" : "主角",
                                key: design.style.picture, slot: .main)
                        if design.style.picture != nil {
                            EditorSegmentedControl(options: [false, true], title: { $0 ? "完整显示" : "填充" },
                                selection: model.optionalStyle(\.fitPicture, default: false))
                            if design.style.fitPicture != true {
                                number("图像缩放", value: model.optionalStyle(\.pictureZoom, default: 1), range: 1...3, reset: 1)
                                number("取景水平", value: model.optionalStyle(\.pictureX, default: 0.5), reset: 0.5)
                                number("取景垂直", value: model.optionalStyle(\.pictureY, default: 0.5), reset: 0.5)
                            }
                        }
                        if scene.hasPhotograph && design.style.picture == nil {
                            hint(scene == .rewind && !part.primary ? "叠加时使用下方正在播放的画面。" : "插入时自动使用所在位置的画面。")
                        }
                    }
                    if scene == .clowned {
                        number("鼻子水平", value: model.style(\.noseX, default: 0.5), reset: 0.5)
                        number("鼻子垂直", value: model.style(\.noseY, default: 0.59), reset: 0.59)
                        number("鼻子大小", value: model.style(\.noseScale, default: 1), range: 0...2, reset: 1)
                    }
                    if scene == .profile {
                        EditorToggle(isOn: model.style(\.fromRight, default: false), title: "从右侧入场")
                    }
                    if scene.avatarSlot || scene == .tapThree || scene == .holdThree {
                        overrideColor("强调色", field: \.accent)
                    }
                }
            }
            if let label = scene.intensityLabel {
                number(label, value: model.style(\.strength, default: 1), range: 0...2, reset: 1)
            }
        }
        if design.scene == nil || design.scene?.canTintBackground == true {
            if design.scene != nil { rule }
            section("背景", icon: .layout) {
                overrideColor("背景颜色", field: \.background, none: design.scene == nil ? "透明" : "原样")
                if design.scene == nil && design.style.background == nil {
                    hint(part.primary ? "透明区域在主轨中以黑色显示。" : "方格代表透明区域，叠加时会露出原画面。")
                }
            }
        }
        if !design.layers.isEmpty {
            rule
            section("图层适配", icon: .layers) {
                let ratio = design.style.referenceAspect
                EditorSegmentedControl(options: [false, true], title: { $0 ? "保持比例" : "跟随画布" },
                    selection: Binding(get: { ratio != nil }, set: { fit in
                        model.fitLayers(to: fit ? model.previewRatio : nil)
                    }))
                if let ratio {
                    menu("基准比例", value: TitleWorkshopModel.ratioName(ratio),
                        items: [.action("使用当前预览比例") { model.fitLayers(to: model.previewRatio) }, .separator]
                            + TitleWorkshopModel.ratios.map { aspect in
                                .action(TitleWorkshopModel.ratioName(aspect), isOn: abs(aspect - ratio) < 0.001) {
                                    model.fitLayers(to: aspect)
                                }
                            })
                    if model.previewRatio < ratio - 0.001 {
                        number("整体垂直", value: model.optionalStyle(\.layerY, default: 0.5), reset: 0.5)
                    } else if model.previewRatio > ratio + 0.001 {
                        number("整体水平", value: model.optionalStyle(\.layerX, default: 0.5), reset: 0.5)
                    }
                    hint("切换画幅时，新增图层按基准比例一起缩放，背景仍铺满画布。")
                } else {
                    hint("图层宽高和位置随画布调整。需要保留原构图时，选择「保持比例」。")
                }
            }
        }
    }

    @ViewBuilder private func layerPanel(_ layer: TitleDesign.Layer) -> some View {
        Button { model.choose(nil) } label: {
            HStack(spacing: 5) {
                AppLineIcon(kind: .chevronLeft, size: 13)
                Text(appLocalized("返回标题设置"))
            }.foregroundStyle(EditorTheme.focus).contentShape(Rectangle())
        }.buttonStyle(.editorToolbarPress)
        section(layer.kind == .text ? "文字" : layer.kind == .image ? "图片" : "形状", icon: layer.kind.icon) {
            if layer.kind == .text {
                textField("内容", key: layer.key, text: model.property(\.text, of: layer), limit: 160, multiline: true)
                EditorSegmentedControl(options: TitleDesign.Font.allCases, title: { $0.title },
                    selection: model.property(\.font, of: layer))
                menu("字重", value: String(layer.weight), items: stride(from: 100, through: 900, by: 100).map { weight in
                    .action(String(weight), isOn: layer.weight == weight) {
                        model.changeLayer(layer.id, key: "weight") { $0.weight = weight }
                    }
                })
            }
            if layer.kind == .image {
                picture("替换图片", key: layer.asset, slot: .layer(layer.id), canClear: false)
            } else {
                EditorHexColorInput(title: "颜色", value: layer.color) {
                    model.property(\.color, of: layer).wrappedValue = $0
                }
            }
            if layer.kind == .image || layer.kind == .box {
                number("圆角", value: model.property(\.radius, of: layer), range: 0...0.5, reset: 0)
            }
        }
        rule
        section("布局", icon: .layout) {
            number("水平", value: model.property(\.x, of: layer), reset: 0.5)
            number("垂直", value: model.property(\.y, of: layer), reset: 0.5)
            number("宽度", value: model.property(\.width, of: layer), range: 0.002...1, reset: TitleDesign.Layer.make(layer.kind).width)
            number("高度", value: model.property(\.height, of: layer), range: 0.002...1, reset: TitleDesign.Layer.make(layer.kind).height)
            number("旋转", value: model.property(\.angle, of: layer), range: -180...180, reset: 0, format: .angle)
            number("不透明度", value: model.property(\.opacity, of: layer), reset: 1)
        }
        rule
        section("动效", icon: .sparkle) {
            menu("入场", value: layer.entrance.title, items: TitleDesign.Entrance.allCases
                .filter { layer.kind == .text || $0 != .type }.map { entrance in
                    .action(entrance.title, isOn: layer.entrance == entrance) {
                        model.property(\.entrance, of: layer).wrappedValue = entrance
                    }
                })
            let seconds = model.motion.map { $0.clip.timeOffset + $0.clip.playbackRate * $0.clip.timing.duration } ?? model.draft.duration
            number("延迟", value: model.property(\.delay, of: layer), range: 0...max(0.01, seconds - 0.01),
                   reset: 0, format: .seconds)
            if layer.entrance != .still {
                number("入场时长", value: model.property(\.enter, of: layer), range: 0...min(10, max(1, seconds)),
                       reset: 0.42, format: .seconds)
            }
            number("淡出时长", value: model.property(\.exit, of: layer), range: 0...min(10, max(1, seconds)),
                   reset: 0.25, format: .seconds)
            if layer.delay >= seconds { hint("图层会在标题结束后出现，请提前入场或延长标题。") }
            hint("选中时显示图层的最终位置。播放可查看完整动效。")
        }
    }

    @ViewBuilder private var soundPanel: some View {
        if model.request.occurrence?.detached == true {
            hint("声音已分离到音频轨")
        } else {
            section("标题音效", icon: .speaker) {
                let sound = model.motion?.clip.soundtrack
                menu("音效", value: sound.map { TitleScene(soundKey: $0.path)?.definition.name ?? "我的音效" } ?? "无",
                     items: self.soundItems(sound))
                if let sound {
                    if let preset = TitleScene(soundKey: sound.path) { hint(preset.definition.sound) }
                    EditorToggle(isOn: Binding(get: { sound.isMuted != true }, set: { enabled in
                        model.modify { $0.motions[0].clip.soundtrack?.isMuted = enabled ? nil : true }
                    }), title: "播放音效")
                    number("音量", value: Binding(get: { sound.volume }, set: { volume in
                        model.modify("volume") { $0.motions[0].clip.soundtrack?.volume = volume }
                    }), reset: 1).disabled(sound.isMuted == true)
                    Button(appLocalized("从头试听")) { model.play(restart: true) }
                        .buttonStyle(.editorQuiet).disabled(sound.isMuted == true)
                }
                hint("悬停预览始终静音。点击播放可试听，音效会随标题一起结束。")
            }
        }
    }

    private var rule: some View { Rectangle().fill(EditorTheme.hairline).frame(height: 1) }

    private func section<Content: View>(_ name: String, icon: AppLineIcon.Kind, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                AppLineIcon(kind: icon, size: 15)
                Text(appLocalized(name)).font(EditorTypography.sectionTitle)
            }.padding(.bottom, 1)
            content()
        }
    }

    private func textField(_ label: String, key: String, text: Binding<String>, limit: Int, multiline: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(appLocalized(label))
                Spacer()
                if focus == key { Text("\(text.wrappedValue.count)/\(limit)").font(EditorTypography.caption.monospacedDigit()) }
            }.foregroundStyle(EditorTheme.secondaryText)
            TextField("", text: Binding(get: { text.wrappedValue }, set: { text.wrappedValue = String($0.prefix(limit)) }),
                      axis: multiline ? .vertical : .horizontal)
                .lineLimit(multiline ? 1...5 : 1...1)
                .textFieldStyle(.plain).font(.appUI(size: 13))
                .focused($focus, equals: key)
                .padding(.vertical, 7).padding(.horizontal, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel(appLocalized(label))
                .accessibilityIdentifier("title.workshop.field." + key)
        }
    }

    private func hint(_ title: String) -> some View {
        Text(appLocalized(title)).font(EditorTypography.helper).foregroundStyle(EditorTheme.secondaryText)
            .fixedSize(horizontal: false, vertical: true).lineSpacing(2)
    }

    private func soundItems(_ sound: VisualClipSound?) -> [RecorderMenuItem] {
        var items: [RecorderMenuItem] = [
            .action("无", isOn: sound == nil) { model.chooseSound(nil) },
            .action("选择音效文件…") { model.loadSound() }
        ]
        for folder in TitleScene.Folder.allCases {
            items += [.separator, .info(folder.rawValue)]
            items += folder.scenes.map { scene in
                .action(scene.definition.name, detail: scene.definition.sound, isOn: sound?.path == scene.soundKey) {
                    model.chooseSound(scene)
                }
            }
        }
        return items
    }

    private func menu(_ name: String, value: String, items: [RecorderMenuItem]) -> some View {
        HStack {
            Text(appLocalized(name)).foregroundStyle(EditorTheme.secondaryText)
            Spacer()
            EditorActionMenu(title: name, items: items) {
                HStack(spacing: 6) {
                    Text(appLocalized(value)).lineLimit(1)
                    AppLineIcon(kind: .chevronDown, size: 12)
                }
                .padding(.horizontal, 9).frame(height: 27)
                .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
            }
        }
    }

    @ViewBuilder private func overrideColor(_ title: String, field: WritableKeyPath<TitleDesign.Style, HexColor?>, none: String = "原样") -> some View {
        if let value = model.design?.style[keyPath: field] {
            HStack(spacing: 5) {
                EditorHexColorInput(title: title, value: value) { color in
                    model.modify("color.\(field)") { $0.motions[0].design?.style[keyPath: field] = color }
                }
                Button { model.modify { $0.motions[0].design?.style[keyPath: field] = nil } } label: {
                    AppLineIcon(kind: .undo, size: 13).frame(width: 20, height: 24).contentShape(Rectangle())
                }.buttonStyle(.editorToolbarPress).help(appLocalized("恢复默认"))
            }
        } else {
            HStack {
                Text(appLocalized(title)).foregroundStyle(EditorTheme.secondaryText)
                Spacer()
                Text(appLocalized(none)).foregroundStyle(EditorTheme.tertiaryText).font(EditorTypography.caption)
                Button(appLocalized("自定义")) {
                    model.modify { $0.motions[0].design?.style[keyPath: field] =
                        field == \.textColor ? .white : .init(rgb24: 0x145DCA) }
                }.buttonStyle(.editorToolbarPress).foregroundStyle(EditorTheme.focus)
            }.frame(height: 27)
        }
    }

    private func picture(_ label: String, key: String?, slot: TitleWorkshopModel.ImageSlot, canClear: Bool = true) -> some View {
        HStack(spacing: 8) {
            if let key, let bytes = model.draft.files[key], let image = NSImage(data: bytes) {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                    .frame(width: 34, height: 34).clipShape(RoundedRectangle(cornerRadius: 6))
            }
            Text(appLocalized(label)).foregroundStyle(EditorTheme.secondaryText)
            Spacer()
            Button(appLocalized(key == nil ? "选取图片" : "替换")) { model.loadImage(slot) }
                .buttonStyle(.editorToolbarPress).foregroundStyle(EditorTheme.focus)
            if key != nil && canClear {
                Button { model.setImage(nil, slot: slot) } label: {
                    AppLineIcon(kind: .close, size: 13).frame(width: 20, height: 24).contentShape(Rectangle())
                }.buttonStyle(.editorToolbarPress).help(appLocalized("恢复默认"))
            }
        }.frame(minHeight: 28)
    }

    enum Unit { case percent, seconds, angle }
    private func number(_ label: String, value: Binding<Double>, range: ClosedRange<Double> = 0...1, reset: Double,
                        format: Unit = .percent, inputLimit: Double? = nil) -> some View {
        HStack(spacing: 9) {
            Text(appLocalized(label)).lineLimit(1).minimumScaleFactor(0.7)
                .frame(width: 62, alignment: .leading).foregroundStyle(EditorTheme.secondaryText)
            EditorSlider(value: value, range: range, resetValue: reset, keyboardStep: format == .angle ? 1 : 0.01,
                         showsFloatingValue: false, onEditingChanged: model.continuousEdit)
                .accessibilityLabel(appLocalized(label))
            TitleNumericField(title: label, value: value, lower: range.lowerBound,
                              upper: inputLimit ?? range.upperBound, unit: format)
        }
    }
}

private struct TitleNumericField: View {
    let title: String
    @Binding var value: Double
    let lower: Double
    let upper: Double
    let unit: TitleWorkshopInspector.Unit
    @FocusState private var focused: Bool
    @State private var text: String?
    private var multiplier: Double { unit == .percent ? 100 : 1 }
    private var display: String {
        (value * multiplier).formatted(.number.precision(.fractionLength(0...2)))
    }
    private var suffix: String { unit == .percent ? "%" : unit == .angle ? "°" : "s" }

    var body: some View {
        TextField("", text: Binding(get: { text ?? display + (focused ? "" : suffix) }, set: { next in
            text = next
            // Apply a valid number before the button can start saving the draft.
            // Retain the typed text so a decimal or minus sign can be completed.
            let trimmed = next.trimmingCharacters(in: CharacterSet(charactersIn: " %°s"))
            if let n = Double(trimmed) ?? (try? Double(trimmed, format: .number)), n.isFinite {
                value = min(upper, max(lower, n / multiplier))
            }
        }))
            .focused($focused).textFieldStyle(.plain)
            .font(EditorTypography.controlValue).multilineTextAlignment(.trailing)
            .frame(width: 55, height: 25).padding(.horizontal, 5)
            .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 6))
            .onSubmit { text = nil }.onChange(of: focused) { _, next in if !next { text = nil } }
            .accessibilityLabel(appLocalized(title))
    }

}

extension TitleDesign.Kind {
    var icon: AppLineIcon.Kind {
        switch self {
        case .text: .text
        case .image: .image
        case .line: .line
        case .arrow: .arrowRight
        case .star: .star
        case .ellipse: .shapeCircle
        default: .shape
        }
    }
}
