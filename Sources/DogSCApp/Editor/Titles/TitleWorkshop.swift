import AppKit
import RecorderCore
import SwiftUI

struct TitleWorkshop: View {
    let store: EditorStore
    let aspect: Double
    @State private var model: TitleWorkshopModel
    @State private var stickerPicker = false
    @State private var confirmDiscard = false
    @Environment(\.dismiss) private var dismiss

    init(store: EditorStore, request: TitleWorkshopRequest, aspect: Double) {
        self.store = store
        self.aspect = aspect
        _model = State(initialValue: TitleWorkshopModel(request: request, aspect: aspect))
    }

    var body: some View {
        let visible = NSScreen.main?.visibleFrame.size ?? .init(width: 1200, height: 800)
        VStack(spacing: 0) {
            header
            Divider()
            if model.canDesign {
                HStack(spacing: 0) {
                    canvasColumn
                    Divider()
                    TitleWorkshopInspector(model: model).frame(width: 292)
                }
            } else {
                groupEditor
            }
            Divider()
            footer
        }
        .font(EditorTypography.controlLabel)
        .foregroundStyle(EditorTheme.primaryText)
        .frame(width: min(972, max(742, visible.width - 66)), height: min(682, max(478, visible.height - 116)))
        .background(EditorTheme.panelSurface)
        .appControlFocusAppearance()
        .disabled(model.busy || confirmDiscard)
        .interactiveDismissDisabled(model.busy || model.dirty)
        .onDisappear { model.pause() }
        .overlay {
            if confirmDiscard {
                ZStack {
                    Color.black.opacity(0.16).ignoresSafeArea().onTapGesture { confirmDiscard = false }
                    VStack(alignment: .leading, spacing: 16) {
                        Text(appLocalized("放弃本次修改？")).font(EditorTypography.pageTitle)
                        Text(appLocalized("关闭后，未保存的标题修改会丢失。"))
                            .foregroundStyle(EditorTheme.secondaryText).fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Spacer()
                            Button(appLocalized("继续编辑")) { confirmDiscard = false }
                                .buttonStyle(.editorQuiet).keyboardShortcut(.cancelAction)
                            Button(appLocalized("放弃修改")) { dismiss() }
                                .buttonStyle(.editorPrimary(minHeight: 32))
                        }
                    }
                    .padding(20).frame(width: 328)
                    .background(EditorTheme.panelSurface, in: RoundedRectangle(cornerRadius: 16))
                    .shadow(color: .black.opacity(0.18), radius: 20, y: 8)
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 11) {
            AppLineIcon(kind: .text, size: 18).foregroundStyle(EditorTheme.focus)
            Text(appLocalized(model.isOccurrence ? "编辑动态标题" : model.request.entry == nil ? "新建模板" : "编辑模板"))
                .font(EditorTypography.pageTitle)
            Divider().frame(height: 18)
            TextField(appLocalized("模板名称"), text: .init(get: { model.draft.name }, set: { value in
                model.modify("name") { $0.name = String(value.prefix(64)) }
            }))
            .textFieldStyle(.plain).font(.appUI(size: 13, weight: .medium))
            .lineLimit(1).padding(.horizontal, 9).frame(maxWidth: 300).frame(height: 30)
            .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 8))
            .accessibilityIdentifier("title.workshop.name")
            Spacer()
            iconButton("撤销", .undo) { model.history(redo: false) }
                .keyboardShortcut("z", modifiers: .command).disabled(!model.canUndo)
            iconButton("重做", .redo) { model.history(redo: true) }
                .keyboardShortcut("z", modifiers: [.command, .shift]).disabled(!model.canRedo)
        }.padding(.horizontal, 18).frame(height: 57)
    }

    private var canvasColumn: some View {
        VStack(spacing: 0) {
            insertTools
            stage
            player
            Divider()
            layerList
        }
        .background(EditorTheme.toolSurface)
    }

    private var insertTools: some View {
        HStack(spacing: 6) {
            tool("文字", .text) { model.insert(.make(.text)) }
            tool("图片", .photoAdd) { model.loadImage(.add) }
            EditorActionMenu(title: "形状", items: [TitleDesign.Kind.box, .ellipse, .line, .arrow, .star, .heart].map { kind in
                .action(TitleDesign.Layer.make(kind).label) { model.insert(.make(kind)) }
            }) {
                HStack(spacing: 2) {
                    toolFace("形状", .shape)
                    AppLineIcon(kind: .chevronDown, size: 11)
                }.padding(.trailing, 5).contentShape(Rectangle())
            }
            Button { stickerPicker.toggle() } label: {
                HStack(spacing: 5) {
                    EditorShelfSymbol(shelf: .stickers, amount: 0)
                        .stroke(style: StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round))
                        .frame(width: 15, height: 15)
                    Text(appLocalized("贴图"))
                }.frame(height: 28).padding(.horizontal, 7).contentShape(Rectangle())
            }.buttonStyle(.editorToolbarPress)
                .popover(isPresented: $stickerPicker, arrowEdge: .bottom) {
                    TitleStickerPicker(library: store.stickerShelf.library) { item in
                        stickerPicker = false
                        model.addSticker(item, library: store.stickerShelf.library)
                    }
                }
            Spacer()
            EditorActionMenu(title: "切换预览比例，不更改项目画布", items: [
                .action("项目比例") { model.previewRatio = aspect }, .separator
            ] + TitleWorkshopModel.ratios.map { ratio in
                .action(ratioLabel(ratio), isOn: abs(model.previewRatio - ratio) < 0.001) { model.previewRatio = ratio }
            }) {
                HStack(spacing: 5) {
                    AppLineIcon(kind: .aspect, size: 14)
                    Text(ratioLabel(model.previewRatio)).font(EditorTypography.caption)
                    AppLineIcon(kind: .chevronDown, size: 12)
                }
                .frame(height: 27).contentShape(Rectangle())
            }
        }
        .padding(.horizontal, 16).frame(height: 45)
    }

    private func ratioLabel(_ ratio: Double) -> String {
        TitleWorkshopModel.ratioName(ratio)
    }

    private var stage: some View {
        GeometryReader { geometry in
            let ratio = model.previewRatio
            let width = min(geometry.size.width, geometry.size.height * ratio)
            let height = width / ratio
            ZStack {
                if model.motion?.primary == true {
                    Color.black
                } else {
                    TitleTemplateBackdrop()
                }
                if let motion = model.motion, let design = motion.design {
                    let pose = motion.previewPose
                    let size = CGSize(width: width * pose.width, height: height * pose.width)
                    ZStack {
                        TitleDesignSurface(part: motion, files: model.draft.files, still: model.request.occurrence?.still,
                            time: model.time, selected: model.showsSelectionPose ? model.selected : nil, aspect: ratio,
                            error: { model.problem = $0 })
                            .allowsHitTesting(false)
                        Color.clear.contentShape(Rectangle()).onTapGesture { model.choose(nil) }
                        if !model.playing {
                            let area = design.style.layerFrame(in: size)
                            ZStack {
                                ForEach(design.layers) { layer in
                                    TitleLayerHandle(model: model, layer: layer, size: area.size)
                                }
                            }
                            .frame(width: area.width, height: area.height)
                            .position(x: area.midX, y: area.midY)
                        }
                    }
                    .frame(width: size.width, height: size.height)
                    .opacity(motion.primary ? 1 : motion.clip.opacity)
                    .position(x: pose.x * width, y: pose.y * height)
                }
            }
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .overlay {
                RoundedRectangle(cornerRadius: 7).strokeBorder(EditorTheme.hairline, lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
            .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
        }
        .padding(.horizontal, 18)
    }

    private var player: some View {
        HStack(spacing: 9) {
            iconButton(model.playing ? "暂停" : "播放", model.playing ? .pause : .play) {
                if model.playing { model.pause() } else { model.play() }
            }
            iconButton("从头播放", .replay) { model.play(restart: true) }
            EditorSlider(value: .init(get: { model.time }, set: { value in
                model.seek(to: value)
            }), range: 0...max(0.01, model.draft.duration), resetValue: 0,
            keyboardStep: 1 / 30, showsFloatingValue: false)
                .accessibilityLabel(appLocalized("播放位置"))
            Text(EditorView.transportTimestamp(model.time) + " / " + EditorView.transportTimestamp(model.draft.duration))
                .font(.system(size: 11, weight: .medium, design: .monospaced)).foregroundStyle(EditorTheme.secondaryText)
            if model.canDesign {
                let audio = model.motion?.clip.soundtrack
                iconButton("音效", audio == nil || audio?.isMuted == true ? .speakerOff : .speaker) {
                    model.showSound.toggle()
                }.foregroundStyle(model.showSound ? EditorTheme.focus : EditorTheme.primaryText)
            }
        }.frame(height: 43).padding(.horizontal, 17)
    }

    private var layerList: some View {
        let layers = model.design?.layers ?? []
        let picked = model.selectedLayer
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                AppLineIcon(kind: .layers, size: 14)
                Text(appLocalized("图层")).font(EditorTypography.sectionTitle)
                Text(String(layers.count + (model.design?.scene != nil ? 1 : 0)))
                    .font(EditorTypography.caption).foregroundStyle(EditorTheme.secondaryText)
                Spacer()
                iconButton("上移一层", .layerUp) { if let picked { model.move(picked.id, up: true) } }
                    .disabled(picked == nil || picked?.id == layers.last?.id)
                iconButton("下移一层", .layerDown) { if let picked { model.move(picked.id, up: false) } }
                    .disabled(picked == nil || picked?.id == layers.first?.id)
                iconButton("制作副本", .duplicate) { if let picked { model.duplicate(picked) } }.disabled(picked == nil)
                iconButton("删除图层", .trash) { if let picked { model.remove(picked.id) } }.disabled(picked == nil)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(layers.reversed()) { layer in
                            layerRow(layer.id, icon: layer.kind.icon, title: layer.label, detail: appLocalized(layer.entrance.title))
                                .id(layer.id)
                        }
                        layerRow(nil, icon: .layout, title: appLocalized(model.design?.scene?.definition.name ?? "标题设置"),
                                 detail: appLocalized(model.motion?.primary == true ? "主轨插入" : "叠加画面"))
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: model.selected) { _, id in if let id { proxy.scrollTo(id) } }
            }
        }
        .padding(.horizontal, 16).padding(.top, 7).padding(.bottom, 9)
        .frame(height: 135)
        .background(EditorTheme.panelSurface)
    }

    private func layerRow(_ id: UUID?, icon: AppLineIcon.Kind, title: String, detail: String) -> some View {
        let selected = model.selected == id && !model.showSound
        return Button { model.choose(id) } label: {
            HStack(spacing: 7) {
                AppLineIcon(kind: icon, size: 14)
                Text(verbatim: title).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                Text(verbatim: detail).font(EditorTypography.caption)
                    .foregroundStyle(selected ? EditorTheme.focus : EditorTheme.secondaryText)
            }
            .foregroundStyle(selected ? EditorTheme.focus : EditorTheme.bodyText)
            .frame(height: 27).padding(.horizontal, 9)
            .background(selected ? EditorTheme.selectionWash : Color.clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }.buttonStyle(.editorToolbarPress)
    }

    private var groupEditor: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                TitleGroupStage(model: model)
                    .padding(.horizontal, 18).padding(.top, 16)
                player
            }.background(EditorTheme.toolSurface)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(appLocalized("模板内容")).font(EditorTypography.sectionTitle)
                    Text(appLocalized("插入后会还原为独立片段。可以在时间线逐项调整，再选中它们存为新模板。"))
                        .font(EditorTypography.helper).foregroundStyle(EditorTheme.secondaryText).lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(model.draft.motions, id: \.clip.id) { part in
                        partLabel(part.primary ? .film : .sparkle, part.clip.titleSceneLabel ?? appLocalized("动效"), part.clip.timing)
                    }
                    ForEach(model.draft.stickers) { s in
                        partLabel(s.titleCard == nil ? .image : .text,
                                  s.titleCard?.text ?? s.annotationTitle ?? appLocalized("图片"), s.timing)
                    }
                    ForEach(model.draft.sounds) { partLabel(.note, appLocalized("音效"), $0.timing) }
                }.padding(16)
            }.frame(width: 265)
        }
    }

    private func partLabel(_ kind: AppLineIcon.Kind, _ title: String, _ timing: OverlayTiming) -> some View {
        Button { model.seek(to: timing.startTime + timing.duration / 2) } label: {
            HStack {
                AppLineIcon(kind: kind, size: 15)
                Text(verbatim: title).lineLimit(1)
                Spacer()
                Text(EditorView.transportTimestamp(timing.startTime)).font(EditorTypography.caption.monospacedDigit())
            }.frame(height: 30).padding(.horizontal, 6)
                .background(EditorTheme.cardFill, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }.buttonStyle(.editorToolbarPress)
    }

    private var footer: some View {
        let editing = model.request.entry != nil || model.isOccurrence
        let action = model.isOccurrence ? "应用到此片段" : editing ? "更新模板" : "保存模板"
        let empty = model.draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(spacing: 10) {
            if model.busy { ActivityRing() }
            if let problem = model.problem {
                Text(verbatim: problem).font(EditorTypography.caption).lineLimit(2).foregroundStyle(EditorTheme.destructiveText)
                    .help(problem)
            } else {
                Text(appLocalized(model.isOccurrence ? "只更新当前片段，保留原有时长。" :
                    editing ? "已放入时间线的标题不受影响。" : "保存后可在所有项目的「我的模板」中使用。"))
                    .font(EditorTypography.helper).foregroundStyle(EditorTheme.secondaryText)
            }
            Spacer(minLength: 0)
            Button(appLocalized("取消")) {
                model.pause()
                if confirmDiscard { confirmDiscard = false }
                else if model.dirty { confirmDiscard = true }
                else { dismiss() }
            }.buttonStyle(.editorQuiet).keyboardShortcut(.cancelAction)
            if editing {
                Button(appLocalized("另存为新模板")) { commit(copy: true) }
                    .buttonStyle(.editorQuiet).disabled(empty || confirmDiscard)
            }
            Button(appLocalized(action)) { commit(copy: false) }
                .buttonStyle(.editorPrimary(minHeight: 32)).disabled(empty || confirmDiscard)
                .accessibilityIdentifier("title.workshop.commit")
        }.padding(.horizontal, 18).frame(height: 58)
    }

    private func commit(copy: Bool) {
        guard !model.busy, !confirmDiscard else { return }
        NSApp.keyWindow?.makeFirstResponder(nil)
        model.pause()
        model.busy = true
        model.problem = nil
        Task {
            do {
                var draft = model.draft
                draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
                if let occurrence = model.request.occurrence, !copy {
                    if model.dirty { try await store.replaceTitle(draft, occurrence: occurrence) }
                } else {
                    let entry = try await store.titleLibrary.save(draft, replacing: copy ? nil : model.request.entry)
                    store.revealTitle(entry)
                }
                dismiss()
            } catch {
                model.problem = appErrorDescription(error)
                model.busy = false
            }
        }
    }

    private func iconButton(_ name: String, _ icon: AppLineIcon.Kind, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            AppLineIcon(kind: icon, size: 16).frame(width: 26, height: 26).contentShape(Rectangle())
        }.buttonStyle(.editorToolbarPress).help(appLocalized(name)).accessibilityLabel(appLocalized(name))
    }

    private func toolFace(_ name: String, _ icon: AppLineIcon.Kind) -> some View {
        HStack(spacing: 5) {
            AppLineIcon(kind: icon, size: 15)
            Text(appLocalized(name)).lineLimit(1)
        }.frame(height: 28).padding(.horizontal, 7)
            .foregroundStyle(EditorTheme.primaryText).contentShape(Rectangle())
    }

    private func tool(_ name: String, _ icon: AppLineIcon.Kind, run: @escaping () -> Void) -> some View {
        Button(action: run) { toolFace(name, icon) }.buttonStyle(.editorToolbarPress)
    }
}

private struct TitleStickerPicker: View {
    let library: EditorStickerLibrary
    let add: (StickerShelfItem) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(appLocalized("贴图")).font(EditorTypography.sectionTitle)
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 3), spacing: 5) {
                    ForEach(library.imports + library.catalog.builtins) { item in
                        if let image = library.thumbnail(item) {
                            Button { add(item) } label: {
                                Image(nsImage: image).resizable().scaledToFit().padding(9)
                                    .frame(maxWidth: .infinity).frame(height: 58)
                                    .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 8))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.editorToolbarPress)
                            .help(item.title).accessibilityLabel(item.title)
                        }
                    }
                }
            }
        }
        .padding(14).frame(width: 302, height: 320)
    }
}

private struct TitleGroupStage: View {
    let model: TitleWorkshopModel
    @State private var frame: NSImage?
    @State private var times = AsyncStream.makeStream(of: Double.self, bufferingPolicy: .bufferingNewest(1))

    var body: some View {
        ZStack {
            TitleTemplateBackdrop()
            if let frame {
                Image(nsImage: frame).resizable().scaledToFit()
            } else if model.problem == nil {
                ActivityRing(20, tint: .white)
            }
        }
        .aspectRatio(model.previewRatio, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: model.time, initial: true) { _, t in times.continuation.yield(t) }
        .task {
            do {
                let preview = try await TitleTemplatePreview(model.request.template)
                defer { preview.close() }
                let ratio = model.previewRatio
                let size = CGSize(width: max(1, round(min(1080, 720 * ratio))),
                                  height: max(1, round(min(720, 1080 / ratio))))
                for await t in times.stream {
                    let cg = try await preview.frame(t, size: size)
                    try Task.checkCancellation()
                    frame = NSImage(cgImage: cg, size: .zero)
                }
            } catch is CancellationError {} catch {
                if !Task.isCancelled { model.problem = appErrorDescription(error) }
            }
        }
    }
}


extension EditorView {
    var titlePreviewAspect: Double {
        let project = editorStore.project
        let size = mediaSession.canvasSourceSize(for: project)
        let hasSize = size.width > 0 && size.height > 0
        let crop = project.canvas.crop.clamped()
        let aspect = hasSize ? size.width / size.height * crop.width / crop.height : 16.0 / 9
        let dimensions = project.canvas.pixelDimensions(resolution: project.exportSettings.resolution,
            sourceAspectRatio: aspect, sourcePixelSize: hasSize
                ? CanvasDimensions(width: Int(size.width), height: Int(size.height)) : nil)
        return Double(dimensions.width) / Double(max(1, dimensions.height))
    }
}
