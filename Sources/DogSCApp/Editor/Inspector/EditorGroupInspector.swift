import RecorderCore
import SwiftUI

/// EDT-079: two or more clips picked together. The title counts them
/// ("3 个柔化"); only the properties they share are shown, a value that
/// differs reads "—", and one change applies to all of them.
struct EditorGroupInspector: View {
    let editorStore: EditorStore
    let items: Set<EditorSelection>
    var onChooseWallpaper: (() async -> BackgroundSource?)? = nil

    static func title(for items: Set<EditorSelection>, timeline: ProjectTimeline) -> String {
        let names = Set(items.map { name(of: $0, timeline: timeline) })
        let noun = names.count == 1 ? names.first! : appLocalized("片段")
        return String(format: appLocalized("%d 个%@"), items.count, noun)
    }

    private static func name(of item: EditorSelection, timeline: ProjectTimeline) -> String {
        switch item {
        case .screenEffect: return appLocalized("画面效果")
        case .mosaic(let id):
            return timeline.mosaicClips.first { $0.id == id }?.style == .spotlight ? appLocalized("突出") : appLocalized("柔化")
        case .zoom: return appLocalized("缩放")
        case .screenMotion: return appLocalized("3D 运镜")
        case .cameraMotion: return appLocalized("摄像头运动")
        case .sticker: return appLocalized("贴图")
        case .animation: return appLocalized("动效")
        case .audioClip: return appLocalized("音频")
        case .subtitle: return appLocalized("字幕")
        case .videoClip: return appLocalized("视频")
        case .primarySegment: return appLocalized("片段")
        default: return appLocalized("片段")
        }
    }

    var batch: EditorBatchProperties {
        .init(items: items, recordingDuration: editorStore.recordingDurations()[RecordingSource.primaryID])
    }
    var project: RecorderProject { editorStore.previewProject }
    var timeline: ProjectTimeline { project.timeline }
    var subtitles: Set<UUID> {
        Set(items.compactMap { if case let .subtitle(id) = $0 { id } else { nil } })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: EditorInterfaceSpacing.sectionGap) {
            primarySections
            overlaySections
            motionSections
            soundSections
            if !subtitles.isEmpty {
                EditorInspectorSection("字幕样式", icon: .subtitle, detail: count(subtitles.count)) {
                    EditorSubtitleStyleControls(editorStore: editorStore, selectedIDs: subtitles)
                }
            }
            HStack {
                Spacer()
                Button(String(format: appLocalized("删除 %d 个"), items.count), role: .destructive) {
                    removeAll()
                }
                .buttonStyle(.editorDestructive)
            }
        }
        .id(items)
        .accessibilityIdentifier("editor.inspector.multiple")
    }

    func count(_ n: Int) -> String? {
        n == items.count ? nil : String(format: appLocalized("选中 %d 个"), n)
    }

    @ViewBuilder
    func slider(_ title: String, _ field: EditorBatchField<Double>, _ range: ClosedRange<Double>,
                _ reset: Double, _ format: EditorSliderValueFormat = .percent) -> some View {
        let values = field.read(project)
        if let first = values.first {
            let mixed = values.contains { abs($0 - first) > 0.000_01 }
            EditorTransactionalSliderRow(editorStore: editorStore, title: title,
                value: Binding(get: { first }, set: { value in
                    guard editorStore.groupSelection == items else { return }
                    editorStore.updateInteraction { field.write(&$0, value) }
                }),
                range: range, resetValue: reset, commandScope: .project,
                format: format, mixedValues: mixed, onError: { editorStore.reportError?($0) })
        }
    }

    @discardableResult
    func set<Value>(_ field: EditorBatchField<Value>, _ value: Value, action: String) -> Bool {
        guard editorStore.groupSelection == items else { return false }
        editorStore.beginContinuousInteraction(commandScope: .project)
        editorStore.updateInteraction { field.write(&$0, value) }
        do { try editorStore.commitInteraction(actionName: appLocalized(action)) }
        catch {
            editorStore.cancelInteraction()
            editorStore.reportError?(error.localizedDescription)
            return false
        }
        return true
    }

    @ViewBuilder
    func toggle(_ title: String, _ field: EditorBatchField<Bool>) -> some View {
        let values = field.read(project)
        if !values.isEmpty {
            let mixed = values.contains(true) && values.contains(false)
            EditorToggle(isOn: Binding(get: { values.allSatisfy { $0 } },
                                       set: { set(field, $0, action: title) }),
                         title: mixed ? appLocalized(title) + "  —" : title)
        }
    }

    private func removeAll() {
        guard editorStore.groupSelection == items else { return }
        do {
            try editorStore.commitInteraction()
            let next = try EditorTimelineView.removingSelection(items: items, primary: batch.primaryIDs,
                keepLast: true, from: editorStore.project, sourceDurations: editorStore.recordingDurations())
            try editorStore.replaceTimeline(with: next, actionName: appLocalized("删除所选"))
            editorStore.clearWorkspaceSelection()
        } catch { editorStore.reportError?(error.localizedDescription) }
    }
}
