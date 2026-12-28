import RecorderCore
import SwiftUI

private enum ScreenEffectCoverage: CaseIterable {
    case whole, range, shots
}

extension EditorInspectorView {
    var screenEffectComparisonButton: some View {
        let active = editorStore.comparesScreenEffects
        return Button {
            editorStore.comparesScreenEffects.toggle()
        } label: {
            Text(appLocalized(active ? "返回效果" : "对比原画"))
                .font(EditorTypography.controlLabel).lineLimit(1)
                .foregroundStyle(active ? EditorTheme.accent : EditorTheme.secondaryText)
                .padding(.horizontal, 7).frame(height: 26).contentShape(Rectangle())
                .background(EditorTheme.accent.opacity(active ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 7))
        .help(appLocalized("只在监视器里隐藏景深、暗角和质感，保留运镜。"))
        .accessibilityIdentifier("editor.effects.compare")
        .onDisappear { editorStore.comparesScreenEffects = false }
        .onChange(of: editorStore.selection) { _, _ in editorStore.comparesScreenEffects = false }
    }

    var defaultEffectTarget: ScreenEffectTarget {
        if case .primarySegment = editorStore.selection { return .segment }
        return .programme
    }

    var screenEffectSummary: String {
        let project = editorStore.previewProject
        let lens = defaultEffectTarget == .segment ? editorStore.sceneEditingPreviewProject.motion.lens : project.motion.lens
        var labels: [String] = []
        if lens.usesDiagonalFocus { labels.append(appLocalized("景深虚化")) }
        if lens.vignetteEnabled { labels.append(appLocalized("暗角")) }
        if lens.texture != .none { labels.append(lens.texture.label) }
        let count = defaultEffectTarget == .programme ? project.timeline.screenEffectClips.count : 0
        if count > 0 {
            let ranges = String(format: appLocalized("%lld 个选区"), Int64(count))
            if labels.isEmpty { return ranges }
            return appLocalized(lens.editingScope == .whole ? "全片" : "仅运镜") + " · " + ranges
        }
        if !labels.isEmpty {
            return labels.count < 3 ? labels.joined(separator: " · ")
                : String(format: appLocalized("%lld 项已启用"), Int64(labels.count))
        }
        if defaultEffectTarget == .programme {
            if case let .edited(segments) = project.timeline.sourceSequence,
               segments.contains(where: { $0.sceneStyle?.motion.lens.hasScreenEffects == true }) {
                return appLocalized("分段设置")
            }
            func custom(_ lens: RecordingLens?, _ texture: LensTextureSettings?) -> Bool {
                guard let lens else { return texture.map { $0.style != .none } ?? false }
                var local = lens.resolved(over: RecordingLens())
                if let texture { local.textureSettings = texture }
                return local.hasScreenEffects
            }
            if project.timeline.zoomClips.contains(where: {
                $0.target == .recording && custom($0.lensOverride, $0.textureOverride)
            }) || project.timeline.screenMotionClips.contains(where: { custom($0.lensOverride, $0.textureOverride) }) {
                return appLocalized("仅运镜")
            }
        }
        return appLocalized("未启用")
    }

    func screenEffectControls(_ target: ScreenEffectTarget) -> some View {
        let settings = editorScreenEffectBinding(store: editorStore, target: target, onError: onError)
        let lens = settings.wrappedValue
        let command = target.command
        return VStack(alignment: .leading, spacing: EditorInterfaceSpacing.sectionGap) {
            coverageControls(target, lens: settings)
            EditorParameterGroup {
                EditorToggle(isOn: settings.usesDiagonalFocus, title: "景深虚化")
                    .accessibilityIdentifier("editor.motion.diagonalFocus")
                    .help(appLocalized("保持焦点清晰，向清晰带两侧逐渐虚化。"))
                if lens.usesDiagonalFocus {
                    EditorSegmentedControl(
                        options: LensFocusDirection.allCases, title: { $0.rawValue },
                        selection: settings.focusDirection
                    )
                    .accessibilityLabel(appLocalized("景深方向"))
                    .help(appLocalized("自动跟随屏幕姿态，手动可固定清晰带角度。"))
                    if lens.focusDirection == .manual {
                        sliderRow("景深角度", value: settings.focusAngle,
                                  resetValue: RecordingLens().focusAngle,
                                  range: -90...90, interactionScope: command, format: .degrees)
                    }
                    sliderRow("虚化强度", value: settings.depth,
                              resetValue: RecordingLens().depth,
                              range: 0...1, interactionScope: command, format: .percent)
                }
                EditorToggle(isOn: settings.vignetteEnabled, title: "暗角")
                    .accessibilityIdentifier("editor.motion.vignette")
                    .help(appLocalized("保留焦点亮度，向画面四周逐渐压暗。"))
                if lens.vignetteEnabled {
                    sliderRow("暗角强度", value: settings.vignetteStrength,
                              resetValue: RecordingLens().vignetteStrength,
                              range: 0...1, interactionScope: command, format: .percent)
                }
            }
            lensTextureControls(target: target, lens: settings)
            if case .shot(let selection) = target,
               !editorStore.previewProject.timeline.localComponents(for: selection).intersection(.appearance).isEmpty {
                resetShotButton(selection, fields: .appearance)
            }
        }
        .onChange(of: lens) { _, _ in editorStore.comparesScreenEffects = false }
    }

    @ViewBuilder
    private func coverageControls(_ target: ScreenEffectTarget, lens: Binding<RecordingLens>) -> some View {
        if case .shot(let selection) = target {
            let customized = !editorStore.previewProject.timeline.localComponents(for: selection)
                .intersection(.appearance).isEmpty
            HStack {
                Text(appLocalized("当前运镜")).font(EditorTypography.controlLabel)
                Spacer()
                Text(appLocalized(customized ? "单独设置" : "沿用默认效果"))
                    .font(EditorTypography.helper).foregroundStyle(EditorTheme.secondaryText)
            }
            .help(appLocalized("本项目新建的缩放和屏幕 3D 会沿用你上次调整的景深和暗角。"))
        } else {
            VStack(alignment: .leading, spacing: 9) {
                EditorSegmentedControl(options: ScreenEffectCoverage.allCases, title: {
                    switch $0 {
                    case .whole: target == .segment ? "本段" : "全片"
                    case .range: "选区"
                    case .shots: "仅运镜"
                    }
                }, selection: Binding(get: {
                    if case .range = target { return .range }
                    return lens.wrappedValue.editingScope == .whole ? .whole : .shots
                }, set: { changeCoverage($0, target: target) }))
                .accessibilityLabel(appLocalized("画面效果范围"))
                .accessibilityIdentifier("editor.effects.coverage")
                if case let .range(id) = target,
                   let clip = editorStore.previewProject.timeline.screenEffectClips.first(where: { $0.id == id }) {
                    rangeControls(clip)
                    Text(appLocalized("在时间线上拖动选区或修剪两端。"))
                        .font(EditorTypography.helper).foregroundStyle(EditorTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                } else if lens.wrappedValue.editingScope == .shotsOnly {
                    let timeline = editorStore.previewProject.timeline
                    let hasShot = !timeline.screenMotionClips.isEmpty || timeline.zoomClips.contains { $0.target == .recording }
                    let scope = appLocalized(target == .segment ? "本段" : "全片")
                    Text(hasShot ? appLocalized("只在屏幕缩放和 3D 运镜期间显示。")
                         : String(format: appLocalized("还没有运镜。选「%@」或「选区」就能看到效果。"), scope))
                        .font(EditorTypography.helper).foregroundStyle(EditorTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func changeCoverage(_ choice: ScreenEffectCoverage, target: ScreenEffectTarget) {
        if choice == .range {
            playbackController.pause()
            do { try editorStore.selectScreenEffect(at: playbackTime, duration: timelineDuration) }
            catch { onError(error.localizedDescription) }
            return
        }
        if case .range = target {
            editorStore.selection = .canvas
            openSettingsPage(.screenEffects)
        }
        let scope: ScreenEffectScope = choice == .shots ? .shotsOnly : .whole
        let value = editorScreenEffectBinding(store: editorStore, target: defaultEffectTarget, onError: onError)
        if value.wrappedValue.editingScope != scope { value.effectScope.wrappedValue = scope }
    }

    private func rangeControls(_ clip: ScreenEffectClip) -> some View {
        HStack(spacing: 8) {
            Button {
                playbackController.seek(to: clip.timing.startTime + clip.timing.duration / 2, pausing: true)
            } label: {
                Text(segmentTimestamp(clip.timing.startTime) + " – " + segmentTimestamp(clip.timing.endTime))
                    .font(EditorTypography.controlLabel.monospacedDigit()).foregroundStyle(EditorTheme.accent)
            }
            .buttonStyle(.editorToolbarPress)
            .help(appLocalized("定位到选区中间"))
            Spacer()
            Button {
                do {
                    try editorStore.removeOverlay(.screenEffect(clip.id), actionName: "删除画面效果")
                    openSettingsPage(.screenEffects)
                } catch { onError(error.localizedDescription) }
            } label: {
                AppLineIcon(kind: .trash, size: 14).frame(width: 24, height: 24)
            }
            .buttonStyle(.editorToolbarPress)
            .accessibilityLabel(appLocalized("删除画面效果"))
            .help(appLocalized("删除画面效果"))
        }
    }

    func resetShotButton(_ selection: EditorSelection, fields: LensComponents) -> some View {
        let title = fields == .appearance ? "沿用默认效果" : fields == .tracking ? "恢复默认跟随" : "恢复默认运动模糊"
        return Button {
            var timeline = editorStore.project.timeline
            timeline.resetShot(selection, fields: fields)
            do { try editorStore.replaceTimeline(with: timeline, actionName: title) }
            catch { onError(error.localizedDescription) }
        } label: {
            EditorSymbolLabel(title, systemImage: "arrow.counterclockwise").frame(maxWidth: .infinity)
        }
        .buttonStyle(.editorQuiet)
    }
}
