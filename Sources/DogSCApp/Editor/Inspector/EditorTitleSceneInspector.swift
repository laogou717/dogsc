import RecorderCore
import SwiftUI

/// Shared by the primary-segment and overlay inspectors. All writes are scoped
/// to the occurrence ID, including a text field losing focus during selection.
extension MotionElementTarget {
    func setTitleText(_ value: String, field: TitleScene.Field, in timeline: inout ProjectTimeline) {
        let next = field.normalized(value)
        let property: AnimationPropertyValue? = next == field.sample ? nil : .string(next)
        switch self {
        case let .overlay(id):
            guard let index = timeline.animationClips.firstIndex(where: { $0.id == id }),
                  timeline.animationClips[index].isDesignedTitle else { return }
            timeline.animationClips[index].properties[field.name] = property
        case let .mainTrack(id):
            guard case var .edited(segments) = timeline.sourceSequence,
                  let index = segments.firstIndex(where: { $0.id == id }), segments[index].media?.isDesignedTitle == true else { return }
            segments[index].media?.properties[field.name] = property
            timeline.sourceSequence = .edited(segments)
        }
    }

    func titleSound(in timeline: ProjectTimeline) -> VisualClipSound? {
        switch self {
        case let .overlay(id):
            return timeline.animationClips.first { $0.id == id }?.soundtrack
        case let .mainTrack(id):
            let settings = timeline.primarySegmentAudioOverrides[id]
            guard settings?.videoAudio?.detachedGroup == nil,
                  var sound = timeline.recordingSegment(id: id)?.media?.transferSound else { return nil }
            sound.volume = settings?.systemVolume ?? sound.volume
            sound.isMuted = settings?.isSystemMuted
            return sound
        }
    }

    func updateTitleSound(in timeline: inout ProjectTimeline, enabled: Bool? = nil, volume: Double? = nil) {
        switch self {
        case let .overlay(id):
            guard let index = timeline.animationClips.firstIndex(where: { $0.id == id }),
                  timeline.animationClips[index].isDesignedTitle else { return }
            if let enabled { timeline.animationClips[index].soundtrack?.isMuted = enabled ? nil : true }
            if let volume { timeline.animationClips[index].soundtrack?.volume = min(max(volume, 0), 1) }
        case let .mainTrack(id):
            guard timeline.recordingSegment(id: id)?.media?.isDesignedTitle == true else { return }
            var settings = timeline.primarySegmentAudioOverrides[id] ?? PrimarySegmentAudioOverrides()
            guard settings.videoAudio?.detachedGroup == nil else { return }
            if let enabled { settings.isSystemMuted = enabled ? nil : true }
            if let volume { settings.systemVolume = min(max(volume, 0), 1) }
            timeline.primarySegmentAudioOverrides[id] = settings.isEmpty ? nil : settings
        }
    }
}

struct EditorTitleSceneInspector: View {
    let store: EditorStore
    let target: MotionElementTarget
    let scene: TitleScene?
    let properties: [String: AnimationPropertyValue]
    @State private var added: [TitleDesign.Layer] = []

    @State private var identifiedSound: (path: String, scene: TitleScene?)?

    private func soundName(_ sound: VisualClipSound) -> String {
        guard let cue = identifiedSound, cue.path == sound.path else { return appLocalized("标题音效") }
        return appLocalized(cue.scene?.definition.sound ?? "我的音效")
    }

    private var name: String {
        if case let .string(name) = properties[TitleDesign.nameKey] { return name }
        return appLocalized(scene?.definition.name ?? "自定义标题")
    }

    private func action(_ title: String, icon: AppLineIcon.Kind, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            HStack(spacing: 6) {
                AppLineIcon(kind: icon, size: 14)
                Text(appLocalized(title)).font(EditorTypography.controlLabel).lineLimit(1).minimumScaleFactor(0.8)
            }.frame(maxWidth: .infinity).frame(height: 30)
                .foregroundStyle(EditorTheme.primaryText)
                .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }.buttonStyle(.editorToolbarPress)
    }

    var body: some View {
        let path = target.titlePath(in: store.previewProject.timeline)
        EditorInspectorSection("标题文字", icon: .text, detail: name) {
            ForEach(scene?.definition.fields ?? []) { field in
                EditorCommittingTextField(title: appLocalized(field.name), text: field.text(in: properties),
                                          limit: field.limit) { value in
                    var timeline = store.project.timeline
                    target.setTitleText(value, field: field, in: &timeline)
                    do { try store.replaceTimeline(with: timeline, actionName: "修改标题文字") }
                    catch { store.reportError?(appErrorDescription(error)) }
                }
                .accessibilityIdentifier("editor.titleScene.field." + field.name)
            }
            ForEach(Array(added.enumerated()), id: \.element.id) { index, layer in
                let field = TitleScene.Field(layer.key, layer.text, 160, multiline: true)
                EditorCommittingTextField(title: appLocalized("文字") + " \(index + 1)",
                    text: field.text(in: properties), limit: field.limit, multiline: true) { value in
                    guard target.titlePath(in: store.project.timeline) == path else { return }
                    commitTimelineEdit(store, action: "修改标题文字") {
                        target.setTitleText(value, field: field, in: &$0)
                    }
                }
            }
            HStack(spacing: 8) {
                action("编辑样式", icon: .sliders) { store.editTitle(target) }
                action("存为模板", icon: .folderAdd) { store.saveTitleSelection([target.selection]) }
            }
        }
        .task(id: path) {
            added = []
            guard let path else { return }
            let url = ProjectFiles.url(path)
            let role = scene?.rawValue ?? TitleDesign.customID
            let fields = try? await Task.detached(priority: .utility) {
                let bytes = try TitleTemplate.boundedFile(url, limit: TitleTemplate.maximumBytes)
                return try TitleDesign.read(String(decoding: bytes, as: UTF8.self), sceneID: role).textLayers
            }.value
            if !Task.isCancelled { added = fields ?? [] }
        }
        if let sound = target.titleSound(in: store.previewProject.timeline) {
            EditorInspectorSection("音效", icon: .speaker, detail: soundName(sound)) {
                EditorToggle(isOn: Binding(
                    get: { target.titleSound(in: store.previewProject.timeline)?.isMuted != true },
                    set: { enabled in
                        commitTimelineEdit(store, action: "切换标题音效") {
                            target.updateTitleSound(in: &$0, enabled: enabled)
                        }
                    }
                ), title: "播放音效")
                .accessibilityIdentifier("editor.titleScene.sound")
                if sound.isMuted != true {
                    timelineSlider(store, "音量", 0...1, resetValue: 1, format: .percent,
                        get: { target.titleSound(in: $0)?.volume ?? 1 },
                        set: { target.updateTitleSound(in: &$0, volume: $1) })
                }
            }
            .task(id: sound.path) {
                let path = sound.path
                let preset = await Task.detached(priority: .utility) { TitleScene.cue(publishedPath: path) }.value
                if !Task.isCancelled { identifiedSound = (path, preset) }
            }
        } else if target.detached(in: store.previewProject.timeline) {
            Text(appLocalized("声音已分离到音频轨"))
                .font(EditorTypography.helper).foregroundStyle(EditorTheme.secondaryText)
        }
    }
}
