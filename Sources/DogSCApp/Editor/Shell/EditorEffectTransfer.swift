import AppKit
import RecorderCore
import SwiftUI

/// Groups shared by the paste sheet and the single-group context menu.
enum PrimaryClipAttribute: CaseIterable, Hashable {
    case canvas, rotation, cursor, camera, motion, mix

    var title: String {
        switch self {
        case .canvas: appLocalized("背景、布局与样机")
        case .rotation: appLocalized("旋转与调平")
        case .cursor: appLocalized("光标样式与运动")
        case .camera: appLocalized("摄像头样式")
        case .motion: appLocalized("运镜样式与镜头效果")
        case .mix: appLocalized("音量与静音")
        }
    }

    fileprivate func apply(_ source: SegmentSceneStyle, to segment: inout RecordingSegment,
                           in project: RecorderProject) {
        let original = segment.sceneStyle ?? SegmentSceneStyle(project: project.sceneProject(for: segment))
        var style = original
        switch self {
        case .canvas:
            style.canvas = source.canvas
            style.canvas.aspectRatio = original.canvas.aspectRatio
            style.canvas.customAspectRatio = original.canvas.customAspectRatio
        case .cursor:
            style.cursor = source.cursor
            style.motion.copyCursorMovement(from: source.motion)
        case .camera:
            style.camera = source.camera
        case .motion:
            style.motion = source.motion
            style.motion.copyCursorMovement(from: original.motion)
        case .mix, .rotation: return
        }
        // Leave inherited scenes linked on a no-op. A custom combination
        // should no longer claim to be the target's unmodified preset.
        guard style != original else { return }
        style.presetID = nil
        style.presetName = nil
        segment.sceneStyle = style
    }
}

private extension MotionStyle {
    mutating func copyCursorMovement(from other: MotionStyle) {
        cursor = other.cursor
        cursorSpringMass = other.cursorSpringMass
        cursorSpringStiffness = other.cursorSpringStiffness
        cursorSpringDamping = other.cursorSpringDamping
    }
}

private enum EditorClipPayload: Codable {
    case primary([RecordingSegment], [UUID: PrimarySegmentAudioOverrides])
    case zoom(ZoomAnimationClip)
    case screen(ScreenMotionClip)
    case camera(CameraMotionClip)
    case screenEffect(ScreenEffectClip)
    case mosaic(MosaicClip)
    case sticker(StickerClip)
    case animation(AnimationClip)
    case audio(AudioClip)
    case subtitle(SubtitleCue)
    case video(VideoClip)

    var attributeGroups: [ClipAttributeGroup] {
        switch self {
        case .primary: PrimaryClipAttribute.allCases.map(ClipAttributeGroup.primary)
        case .zoom, .screen: [.framing, .transition, .lens]
        case .camera: [.framing, .transition]
        case let .screenEffect(clip):
            [(LensComponents.focus, ClipAttributeGroup.focus), (.vignette, .vignette), (.texture, .texture)]
                .compactMap { clip.components.contains($0.0) ? $0.1 : nil }
        case .mosaic: [.placement, .mosaic, .transition]
        case .sticker: [.placement, .opacity, .border, .backdrop, .transition]
        case .animation: [.placement, .opacity]
        case .audio: [.mix, .fades, .ducking]
        case .subtitle: [.font, .colors, .baseline, .secondary, .transition]
        case .video: [.placement, .rotation, .opacity, .mask, .content, .cameraMode, .volume]
        }
    }

    var duration: TimeInterval {
        switch self {
        case let .primary(segments, _): segments.reduce(0) { $0 + $1.outputDuration }
        case let .zoom(clip): clip.duration
        case let .screen(clip): clip.timing.duration
        case let .camera(clip): clip.timing.duration
        case let .screenEffect(clip): clip.timing.duration
        case let .mosaic(clip): clip.timing.duration
        case let .sticker(clip): clip.timing.duration
        case let .animation(clip): clip.timing.duration
        case let .audio(clip): clip.timing.duration
        case let .subtitle(cue): cue.timing.duration
        case let .video(clip): clip.timing.duration
        }
    }

    func supportsAttributes(_ selection: EditorSelection?) -> Bool {
        switch (self, selection) {
        case (.primary, .primarySegment): true
        case (.subtitle, .subtitle), (.video, .videoClip), (.zoom, .zoom), (.screen, .screenMotion), (.camera, .cameraMotion),
             (.screenEffect, .screenEffect), (.mosaic, .mosaic), (.sticker, .sticker), (.animation, .animation), (.audio, .audioClip): true
        default: false
        }
    }
}

private struct LegacyEditorCopiedClip: Decodable {
    let payload: EditorClipPayload
    let stickerSourceURL: URL?
    var projectURL: URL?
    var sessionID: EditorSessionID?
}

private struct EditorCopiedSelection: Codable {
    struct Item: Codable {
        let start: TimeInterval
        let payload: EditorClipPayload
        var stickerSourceURL: URL?
    }

    let items: [Item]
    let projectURL: URL?
    let sessionID: EditorSessionID?
    // Full-clip paste keeps inheritance. Attribute paste needs the resolved
    // appearance as it was at Copy, even for a cut with no local overrides.
    var primaryAppearance: SegmentSceneStyle?
    var subtitleAppearance: SubtitleStyle?

    var attributeSource: EditorClipPayload? {
        guard items.count == 1, let source = items.first?.payload else { return nil }
        // A run of consecutive primary cuts occupies just one clipboard item.
        if case let .primary(parts, _) = source, parts.count != 1 { return nil }
        return source
    }
}

enum EditorClipPasteError: LocalizedError {
    case insufficientSpace, occupiedLane, unavailableImage, unavailableCamera, changedDuringImport, differentProject
    case changedSelection, changedClipboard
    var errorDescription: String? {
        switch self {
        case .changedSelection: appLocalized("所选片段已改变，请重新选择。")
        case .changedClipboard: appLocalized("剪贴板内容已更改，请重新复制源片段。")
        case .insufficientSpace: appLocalized("此位置到片尾的时长不足，无法粘贴完整片段。请选择更靠前的位置。")
        case .occupiedLane: appLocalized("此处已有同轨道动画，无法粘贴完整片段。请在足够长的空白处粘贴。")
        case .unavailableImage: appLocalized("复制的贴图源文件已不可用，请重新复制该贴图。")
        case .unavailableCamera: appLocalized("当前项目没有摄像头素材，无法粘贴摄像运动片段。")
        case .changedDuringImport: appLocalized("导入贴图期间时间线已改变，请重新粘贴。")
        case .differentProject: appLocalized("请在原项目内粘贴主轨道片段；跨项目请使用“导入录屏项目”。")
        }
    }
}

/// One clipboard snapshot supports two commands: duplicate the full authored
/// clip, or transfer attributes into a compatible selection without retiming it.
@MainActor
final class EditorClipClipboard {
    static let shared = EditorClipClipboard()
    private let pasteboard: NSPasteboard
    private var cachedChangeCount: Int?
    private var cachedSelection: EditorCopiedSelection?
    private let maximumPayloadSize = 16 * 1_024 * 1_024
    private let pasteboardType = NSPasteboard.PasteboardType("cn.laogou.dogsc.timeline-clips.v3")
    private let legacyType = NSPasteboard.PasteboardType("cn.laogou.dogsc.timeline-clip.v2")

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    var hasClip: Bool { copiedSelection() != nil }

    func supportsAttributes(_ selection: EditorSelection?) -> Bool {
        copiedSelection()?.attributeSource?.supportsAttributes(selection) == true
    }

    /// One clipboard read drives the menu's title, availability and target count.
    struct AttributePaste {
        let targets: Set<EditorSelection>
        let hint: String?

        var menuTitle: String {
            if let hint { return String(format: appLocalized("粘贴属性（%@）"), hint) }
            if targets.count > 1 { return String(format: appLocalized("粘贴属性到 %d 个片段"), targets.count) }
            return appLocalized("粘贴属性")
        }
    }

    func attributePaste(in selections: Set<EditorSelection>) -> AttributePaste {
        guard let snapshot = copiedSelection() else { return .init(targets: [], hint: appLocalized("请先复制一个片段")) }
        guard let source = snapshot.attributeSource else { return .init(targets: [], hint: appLocalized("请只复制一个源片段")) }
        guard !source.attributeGroups.isEmpty else { return .init(targets: [], hint: appLocalized("没有可粘贴的属性")) }
        guard !selections.isEmpty else { return .init(targets: [], hint: appLocalized("请选择要应用属性的片段")) }
        let targets = selections.filter { source.supportsAttributes($0) }
        return .init(targets: targets, hint: targets.isEmpty ? appLocalized("请选择同类片段") : nil)
    }

    func attributeTargets(in selections: Set<EditorSelection>) -> Set<EditorSelection> {
        attributePaste(in: selections).targets
    }

    static func isClip(_ selection: EditorSelection?) -> Bool {
        EditorTimelineDeleteTarget(selection: selection) != nil
    }

    /// Build the selection in memory. Duplicating may share all the same
    /// source, timing and layer rules as Paste without touching NSPasteboard.
    private func snapshot(from store: EditorStore, selections: Set<EditorSelection>,
                          context: EditorSessionContext) throws -> (clips: EditorCopiedSelection, end: TimeInterval) {
        try store.commitInteraction()
        var primaryEnd: TimeInterval = 0
        let timeline = store.project.timeline
        var items: [EditorCopiedSelection.Item] = []
        let primaryIDs = Set(selections.compactMap { selection -> UUID? in
            if case let .primarySegment(id) = selection { return id }
            return nil
        })
        if !primaryIDs.isEmpty {
            let map = try TimelineMap(sourceSequence: timeline.sourceSequence, sourceDurations: store.recordingDurations())
            // A primary-only copy has always packed the selected cuts together.
            // In a mixed selection keep each run aligned with the timed tracks.
            var runs: [[ResolvedRecordingSegment]] = []
            var startsRun = true
            for segment in map.segments {
                guard primaryIDs.contains(segment.id) else {
                    startsRun = primaryIDs.count != selections.count
                    continue
                }
                primaryEnd = max(primaryEnd, segment.outputEnd)
                if startsRun || runs.isEmpty { runs.append([]) }
                runs[runs.count - 1].append(segment)
                startsRun = false
            }
            for run in runs {
                let segments = run.map {
                    RecordingSegment(id: $0.id, sourceStart: $0.sourceStart, sourceDuration: $0.sourceDuration,
                                     playbackRate: $0.playbackRate, media: $0.media, sourceID: $0.sourceID,
                                     sceneStyle: $0.sceneStyle, crop: $0.crop, mediaRotation: $0.mediaRotation)
                }
                var overrides: [UUID: PrimarySegmentAudioOverrides] = [:]
                for segment in segments { overrides[segment.id] = timeline.primarySegmentAudioOverrides[segment.id] }
                items.append(.init(start: run[0].outputStart, payload: .primary(segments, overrides)))
            }
        }
        for clip in timeline.zoomClips where selections.contains(.zoom(clip.id)) {
            items.append(.init(start: clip.startTime, payload: .zoom(clip)))
        }
        for clip in timeline.screenMotionClips where selections.contains(.screenMotion(clip.id)) {
            items.append(.init(start: clip.timing.startTime, payload: .screen(clip)))
        }
        for clip in timeline.cameraMotionClips where selections.contains(.cameraMotion(clip.id)) {
            items.append(.init(start: clip.timing.startTime, payload: .camera(clip)))
        }
        for clip in timeline.screenEffectClips where selections.contains(.screenEffect(clip.id)) {
            items.append(.init(start: clip.timing.startTime, payload: .screenEffect(clip)))
        }
        for clip in timeline.mosaicClips where selections.contains(.mosaic(clip.id)) {
            items.append(.init(start: clip.timing.startTime, payload: .mosaic(clip)))
        }
        for clip in timeline.audioClips where selections.contains(.audioClip(clip.id)) {
            items.append(.init(start: clip.timing.startTime, payload: .audio(clip)))
        }
        for cue in timeline.subtitleCues where selections.contains(.subtitle(cue.id)) {
            items.append(.init(start: cue.timing.startTime, payload: .subtitle(cue)))
        }
        // Allocate destination visual layers back to front, even when the
        // upper clip starts earlier than the lower one.
        var visuals: [(layer: Int, rank: Int, id: String, item: EditorCopiedSelection.Item)] = []
        for clip in timeline.videoClips where selections.contains(.videoClip(clip.id)) {
            visuals.append((clip.layerIndex, 0, clip.id.uuidString, .init(start: clip.timing.startTime, payload: .video(clip))))
        }
        for clip in timeline.stickerClips where selections.contains(.sticker(clip.id)) {
            visuals.append((clip.layerIndex, 1, clip.id.uuidString, .init(start: clip.timing.startTime, payload: .sticker(clip),
                                                                        stickerSourceURL: context.projectAssetURL(for: clip.relativePath))))
        }
        for clip in timeline.animationClips where selections.contains(.animation(clip.id)) {
            visuals.append((clip.layerIndex, 2, clip.id.uuidString, .init(start: clip.timing.startTime, payload: .animation(clip))))
        }
        items += visuals.sorted { ($0.layer, $0.rank, $0.id) < ($1.layer, $1.rank, $1.id) }.map(\.item)
        let count = items.reduce(0) { total, item in
            if case let .primary(segments, _) = item.payload { return total + segments.count }
            return total + 1
        }
        // Never remove part of a stale selection on Cut.
        guard !items.isEmpty, count == selections.count else { throw EditorClipPasteError.changedSelection }
        var snapshot = EditorCopiedSelection(items: items, projectURL: context.hostActions.projectPackageURL()?.standardizedFileURL,
                                             sessionID: store.sessionID)
        if count == 1, case let .primary(parts, _) = snapshot.attributeSource, let part = parts.first {
            snapshot.primaryAppearance = part.sceneStyle ?? SegmentSceneStyle(project: store.project.sceneProject(for: part))
        }
        if case let .subtitle(cue) = snapshot.attributeSource {
            snapshot.subtitleAppearance = cue.styleOverride ?? timeline.subtitleStyle
        }
        // Primary-only groups are packed. For non-adjacent cuts the insertion
        // point is the end of the last original, not the end of the packed copy.
        let end = items.reduce(primaryEnd) { max($0, $1.start + $1.payload.duration) }
        return (snapshot, end)
    }

    func copy(from store: EditorStore, selections: Set<EditorSelection>, context: EditorSessionContext) throws {
        let write = try prepareCopy(from: store, selections: selections, context: context)
        try write()
    }

    fileprivate func prepareCopy(from store: EditorStore, selections: Set<EditorSelection>,
                                 context: EditorSessionContext) throws -> @MainActor () throws -> Void {
        let snapshot = try snapshot(from: store, selections: selections, context: context).clips
        let data = try JSONEncoder().encode(snapshot)
        guard data.count <= maximumPayloadSize else { throw CocoaError(.fileReadTooLarge) }
        return { [pasteboard, pasteboardType] in
            pasteboard.clearContents()
            guard pasteboard.setData(data, forType: pasteboardType) else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    func pasteAttributes(into store: EditorStore, selection: EditorSelection?) throws {
        guard let selection else { return }
        try pasteAttributes(into: store, selections: [selection])
    }

    func attributeRequest(for store: EditorStore, selections: Set<EditorSelection>) throws -> AttributePasteRequest? {
        let paste = attributePaste(in: selections)
        guard !paste.targets.isEmpty, let source = copiedSelection()?.attributeSource,
              !source.attributeGroups.isEmpty, let change = cachedChangeCount else { return nil }
        try store.commitInteraction()
        return AttributePasteRequest(session: store.sessionID, revision: store.projectRevision,
            clipboardChange: change, targets: paste.targets, groups: source.attributeGroups)
    }

    @discardableResult
    func pasteAttributes(into store: EditorStore, request: AttributePasteRequest,
                         groups: Set<ClipAttributeGroup>, projectURL: URL? = nil) throws -> Int {
        guard !groups.isEmpty else { return 0 }
        guard request.clipboardChange == pasteboard.changeCount else { throw EditorClipPasteError.changedClipboard }
        guard request.session == store.sessionID, request.revision == store.projectRevision,
              groups.isSubset(of: request.groups) else {
            throw EditorClipPasteError.changedSelection
        }
        return try pasteAttributes(into: store, selections: request.targets, projectURL: projectURL, groups: groups)
    }

    /// Resolve targets once, apply only compatible attributes, then validate
    /// and publish the entire change as a single undoable timeline command.
    @discardableResult
    func pasteAttributes(into store: EditorStore, selections: Set<EditorSelection>,
                         projectURL: URL? = nil, only attribute: PrimaryClipAttribute? = nil) throws -> Int {
        try pasteAttributes(into: store, selections: selections, projectURL: projectURL,
                            groups: attribute.map { [.primary($0)] })
    }

    private func pasteAttributes(into store: EditorStore, selections: Set<EditorSelection>,
                                 projectURL: URL?, groups: Set<ClipAttributeGroup>?) throws -> Int {
        guard let copied = copiedSelection(), let source = copied.attributeSource else { return 0 }
        let available = Set(source.attributeGroups)
        let chosen = groups ?? available
        guard !chosen.isEmpty, chosen.isSubset(of: available) else { return 0 }
        let targets = selections.filter { source.supportsAttributes($0) }
        guard !targets.isEmpty else { return 0 }
        try store.commitInteraction()
        var timeline = store.project.timeline
        if case let .primary(parts, overrides) = source, let original = parts.first {
            var segments: [RecordingSegment]
            switch timeline.sourceSequence {
            case .edited(let parts): segments = parts
            case .fullRecording:
                let map = try TimelineMap(sourceSequence: .fullRecording, sourceDurations: store.recordingDurations())
                segments = [.init(id: TimelineMap.fullRecordingSegmentID, sourceStart: 0, sourceDuration: map.outputDuration)]
            }
            let style = copied.primaryAppearance ?? original.sceneStyle
            let copiesCanvas = chosen.contains(.primary(.canvas))
            if copiesCanvas, let style, copied.sessionID != store.sessionID,
               copied.projectURL == nil || copied.projectURL != projectURL?.standardizedFileURL {
                switch style.canvas.backgroundSource {
                case .projectImage, .projectVideo: throw EditorClipPasteError.differentProject
                default: break
                }
            }
            var updated = 0
            for index in segments.indices where targets.contains(.primarySegment(segments[index].id)) {
                let id = segments[index].id
                if chosen == available {
                    segments[index].sceneStyle = style
                } else {
                    for group in PrimaryClipAttribute.allCases where group != .mix && group != .rotation && chosen.contains(.primary(group)) {
                        guard let style else { throw EditorClipPasteError.changedSelection }
                        group.apply(style, to: &segments[index], in: store.project)
                    }
                }
                if chosen.contains(.primary(.rotation)), segments[index].media?.motionPath == nil {
                    segments[index].mediaRotation = original.mediaRotation
                }
                if copiesCanvas, segments[index].media != nil {
                    segments[index].media?.usesFrameStyle = original.media?.usesFrameStyle ?? true
                }
                // Only the mix is portable. A detached audio relationship,
                // media identity, local crop and timing belong to the target.
                if chosen.contains(.primary(.mix)) {
                    var mix = overrides[original.id] ?? PrimarySegmentAudioOverrides()
                    mix.videoAudio = timeline.primarySegmentAudioOverrides[id]?.videoAudio
                    timeline.primarySegmentAudioOverrides[id] = mix.isEmpty ? nil : mix
                }
                updated += 1
            }
            guard updated == targets.count else { throw EditorClipPasteError.changedSelection }
            timeline.sourceSequence = .edited(segments)
        } else if case let .subtitle(cue) = source {
            let style = copied.subtitleAppearance ?? cue.styleOverride ?? timeline.subtitleStyle
            let indices = timeline.subtitleCues.indices.filter { targets.contains(.subtitle(timeline.subtitleCues[$0].id)) }
            guard indices.count == targets.count else { throw EditorClipPasteError.changedSelection }
            for index in indices {
                var result = timeline.subtitleCues[index].styleOverride ?? timeline.subtitleStyle
                if chosen.contains(.font) {
                    result.font = style.font
                    result.fontFamily = style.fontFamily
                    result.bold = style.bold
                    result.fontScale = style.fontScale
                }
                if chosen.contains(.colors) {
                    result.textColor = style.textColor
                    result.backgroundOpacity = style.backgroundOpacity
                }
                if chosen.contains(.baseline) { result.bottomMargin = style.bottomMargin }
                if chosen.contains(.secondary) { result.showsSecondary = style.showsSecondary }
                if chosen.contains(.transition) { result.entrance = style.entrance }
                timeline.subtitleCues[index].styleOverride = result == timeline.subtitleStyle ? nil : result
            }
        } else {
            for target in targets {
                try applyAttributes(source, groups: chosen, to: target, in: &timeline)
            }
            if chosen.contains(.transition) {
                try finishPlacement(in: &timeline, selections: Array(targets), includePredecessor: false,
                                    defaultTransition: store.project.motion.defaultZoomTransitionDuration)
            }
        }
        try store.replaceTimeline(with: timeline, actionName: appLocalized("粘贴属性"))
        return targets.count
    }

    private func applyAttributes(_ source: EditorClipPayload, groups: Set<ClipAttributeGroup>, to selection: EditorSelection,
                                 in timeline: inout ProjectTimeline) throws {
        switch (source, selection) {
        case let (.zoom(source), .zoom(id)):
            guard let index = timeline.zoomClips.firstIndex(where: { $0.id == id }) else { throw EditorClipPasteError.changedSelection }
            var copy = timeline.zoomClips[index]
            if groups.contains(.framing) {
                copy.scale = source.scale
                copy.focus = source.focus
                copy.origin = copy.target == .overlayVideo ? .manual : source.origin
            }
            if groups.contains(.transition) {
                copy.paceMode = source.paceMode
                copy.easing = source.easing
                copy.customCurve = source.customCurve
                copy.enterDuration = source.preferredEnterDuration ?? source.enterDuration
                copy.exitDuration = source.preferredExitDuration ?? source.exitDuration
                copy.preferredEnterDuration = copy.enterDuration
                copy.preferredExitDuration = copy.exitDuration
                copy.enterProgressOffset = 0
                copy.exitProgressOffset = 0
                copy.transitionIntentVersion = source.transitionIntentVersion
            }
            if groups.contains(.framing) || groups.contains(.transition) { copy.movementGroupID = nil }
            if groups.contains(.lens) {
                copy.lensOverride = source.lensOverride
                copy.textureOverride = source.textureOverride
            }
            timeline.zoomClips[index] = copy
        case let (.screen(source), .screenMotion(id)):
            guard let index = timeline.screenMotionClips.firstIndex(where: { $0.id == id }) else { throw EditorClipPasteError.changedSelection }
            let target = timeline.screenMotionClips[index]
            // Framing includes the private follow reference for automatic shots.
            var copy = groups.contains(.framing) ? source : target
            copy.id = target.id
            copy.groupID = target.groupID
            copy.timing = target.timing
            if groups.contains(.transition) {
                copy.timing = source.timing
                preservePlacement(of: target.timing, in: &copy.timing)
            }
            copy.entrance = groups.contains(.transition) ? source.entrance : target.entrance
            copy.paceMode = groups.contains(.transition) ? source.paceMode : target.paceMode
            copy.lensOverride = groups.contains(.lens) ? source.lensOverride : target.lensOverride
            copy.textureOverride = groups.contains(.lens) ? source.textureOverride : target.textureOverride
            timeline.screenMotionClips[index] = copy
        case let (.camera(source), .cameraMotion(id)):
            guard let index = timeline.cameraMotionClips.firstIndex(where: { $0.id == id }) else { throw EditorClipPasteError.changedSelection }
            var copy = timeline.cameraMotionClips[index]
            if groups.contains(.framing) { copy.target = source.target }
            if groups.contains(.transition) {
                copy.timing = source.timing
                preservePlacement(of: timeline.cameraMotionClips[index].timing, in: &copy.timing)
            }
            timeline.cameraMotionClips[index] = copy
        case let (.screenEffect(source), .screenEffect(id)):
            guard let index = timeline.screenEffectClips.firstIndex(where: { $0.id == id }) else { throw EditorClipPasteError.changedSelection }
            let target = timeline.screenEffectClips[index]
            var fields: LensComponents = []
            if groups.contains(.focus) { fields.insert(.focus) }
            if groups.contains(.vignette) { fields.insert(.vignette) }
            if groups.contains(.texture) { fields.insert(.texture) }
            var patch = source.lens
            patch.overrides = fields
            var result = patch.resolved(over: target.lens)
            result.overrides = target.components.union(fields)
            timeline.screenEffectClips[index].lens = fields == .appearance ? source.lens : result
        case let (.mosaic(source), .mosaic(id)):
            guard let index = timeline.mosaicClips.firstIndex(where: { $0.id == id }) else { throw EditorClipPasteError.changedSelection }
            var copy = timeline.mosaicClips[index]
            if groups.contains(.placement) {
                copy.sourceRect = source.sourceRect
                copy.cornerRadius = source.cornerRadius
            }
            if groups.contains(.mosaic) {
                copy.style = source.style
                copy.intensity = source.intensity
                copy.spotlightDimming = source.spotlightDimming
            }
            if groups.contains(.transition) {
                copy.transitionStyle = source.transitionStyle
                copy.transitionInDuration = source.transitionInDuration
                copy.transitionOutDuration = source.transitionOutDuration
            }
            timeline.mosaicClips[index] = copy
        case let (.sticker(source), .sticker(id)):
            guard let index = timeline.stickerClips.firstIndex(where: { $0.id == id }) else { throw EditorClipPasteError.changedSelection }
            var copy = timeline.stickerClips[index]
            if groups.contains(.placement) {
                copy.position = source.position
                copy.width = source.width
                copy.rotationDegrees = source.rotationDegrees
            }
            if groups.contains(.opacity) { copy.opacity = source.opacity }
            if groups.contains(.border) {
                copy.cornerRadius = source.cornerRadius
                copy.borderWidth = source.borderWidth
                copy.borderColor = source.borderColor
                copy.shadowOpacity = source.shadowOpacity
                copy.shadowRadius = source.shadowRadius
                copy.shadowOffsetX = source.shadowOffsetX
                copy.shadowOffsetY = source.shadowOffsetY
            }
            if groups.contains(.backdrop) {
                copy.backdropBlur = source.backdropBlur
                copy.backdropBlurIncludesCamera = source.backdropBlurIncludesCamera
                copy.hidesScreen = source.hidesScreen
                copy.hidesCamera = source.hidesCamera
            }
            if groups.contains(.transition) {
                copy.animation = source.animation
                copy.animationCurve = source.animationCurve
                copy.exitAnimation = source.exitAnimation
                copy.enterDuration = source.enterDuration
                copy.exitDuration = source.exitDuration
            }
            timeline.stickerClips[index] = copy
        case let (.animation(source), .animation(id)):
            guard let index = timeline.animationClips.firstIndex(where: { $0.id == id }) else { throw EditorClipPasteError.changedSelection }
            // Never transfer the document or its edited title/image content.
            if groups.contains(.placement) {
                timeline.animationClips[index].position = source.position
                timeline.animationClips[index].width = source.width
            }
            if groups.contains(.opacity) { timeline.animationClips[index].opacity = source.opacity }
        case let (.video(source), .videoClip(id)):
            guard let index = timeline.videoClips.firstIndex(where: { $0.id == id }) else { throw EditorClipPasteError.changedSelection }
            var video = timeline.videoClips[index]
            if groups.contains(.placement) {
                video.position = source.position
                video.width = source.width
            }
            if groups.contains(.rotation) { video.mediaRotation = source.mediaRotation }
            if groups.contains(.opacity) { video.opacity = source.opacity }
            if groups.contains(.mask) {
                video.maskShape = source.maskShape
                video.maskCornerRadius = source.maskCornerRadius
            }
            if groups.contains(.content) {
                video.contentScale = source.contentScale
                video.contentPosition = source.contentPosition
            }
            if groups.contains(.cameraMode) { video.cameraMode = source.cameraMode }
            if groups.contains(.volume) { video.volume = source.volume }
            timeline.videoClips[index] = video
        case let (.audio(source), .audioClip(id)):
            guard let index = timeline.audioClips.firstIndex(where: { $0.id == id }) else { throw EditorClipPasteError.changedSelection }
            var audio = timeline.audioClips[index]
            if groups.contains(.mix) {
                audio.volume = source.volume
                audio.isMuted = source.isMuted
            }
            if groups.contains(.fades) {
                audio.fadeIn = min(source.fadeIn, audio.timing.duration)
                audio.fadeOut = min(source.fadeOut, audio.timing.duration)
            }
            if groups.contains(.ducking) { audio.ducksUnderSpeech = source.ducksUnderSpeech }
            timeline.audioClips[index] = audio
        default: throw EditorClipPasteError.changedSelection
        }
    }

    func pasteClip(into store: EditorStore, context: EditorSessionContext,
                   at proposedTime: TimeInterval, outputDuration: TimeInterval,
                   frameDuration: TimeInterval, edgeTolerance: TimeInterval) async throws
        -> (selections: [EditorSelection], startTime: TimeInterval)? {
        guard let copied = copiedSelection() else { return nil }
        return try await place(copied, into: store, context: context, at: proposedTime, outputDuration: outputDuration,
                               mode: .paste(frameDuration: frameDuration, tolerance: edgeTolerance))
    }

    func duplicate(_ selections: Set<EditorSelection>, in store: EditorStore, context: EditorSessionContext,
                   outputDuration: TimeInterval) async throws
        -> (selections: [EditorSelection], startTime: TimeInterval)? {
        let source = try snapshot(from: store, selections: selections, context: context)
        return try await place(source.clips, into: store, context: context, at: source.end,
                               outputDuration: outputDuration, mode: .duplicate)
    }

    private enum Insertion {
        case duplicate
        case paste(frameDuration: TimeInterval, tolerance: TimeInterval)

        var label: String {
            switch self {
            case .duplicate: appLocalized("制作副本")
            case .paste: appLocalized("粘贴片段")
            }
        }
    }

    private func place(_ copied: EditorCopiedSelection, into store: EditorStore, context: EditorSessionContext,
                       at proposedTime: TimeInterval, outputDuration: TimeInterval,
                       mode: Insertion) async throws
        -> (selections: [EditorSelection], startTime: TimeInterval)? {
        guard let first = copied.items.min(by: { $0.start < $1.start }) else { return nil }
        try Task.checkCancellation()
        try store.commitInteraction()
        let before = store.project.timeline
        var timeline = before
        let includesPrimary = copied.items.contains { if case .primary = $0.payload { true } else { false } }
        let span = copied.items.reduce(0.0) { max($0, ($1.start - first.start) + $1.payload.duration) }
        var start = proposedTime
        if case let .paste(frameDuration, tolerance) = mode {
            start = insertionTime(for: first.payload, in: before, proposed: proposedTime, outputDuration: outputDuration,
                                  span: includesPrimary ? first.payload.duration : span,
                                  frameDuration: frameDuration, edgeTolerance: tolerance)
        }
        var end = outputDuration
        var pasted: [EditorSelection] = []
        let sourceDurations = store.recordingDurations()
        // Ripple the destination first. All timed clips then use one translation
        // from the copied group's earliest start on the final output clock.
        for item in copied.items {
            guard case let .primary(originals, overrides) = item.payload else { continue }
            guard copied.sessionID == store.sessionID || (copied.projectURL != nil &&
                    copied.projectURL == context.hostActions.projectPackageURL()?.standardizedFileURL) else {
                throw EditorClipPasteError.differentProject
            }
            let map = try TimelineMap(sourceSequence: timeline.sourceSequence, sourceDurations: sourceDurations)
            let offset = item.start - first.start
            let proposed = start + offset
            if offset > 0, proposed > map.outputDuration + 0.000_001 { throw EditorClipPasteError.insufficientSpace }
            let time = RecordingProjectImport.insertionTime(proposed, map: map)
            if pasted.isEmpty { start = time - offset }
            var copiedOverrides: [UUID: PrimarySegmentAudioOverrides] = [:]
            let segments = originals.map { original in
                var segment = original
                segment.id = UUID()
                copiedOverrides[segment.id] = overrides[original.id]
                return segment
            }
            timeline = try ProjectTimelineEditing.insertPrimarySegments(in: timeline, segments: segments,
                audioOverrides: copiedOverrides, atOutputTime: time, sourceDurations: sourceDurations)
            end = map.outputDuration + item.payload.duration
            pasted += segments.map { .primarySegment($0.id) }
        }
        var imports: [ImportedProjectOverlayAsset] = []
        var publishedTitles: [ImportedProjectOverlayAsset] = []
        var screenGroups: Set<UUID> = []
        var cameraGroups: Set<UUID> = []
        var movements: Set<UUID> = []
        for item in copied.items {
            switch item.payload {
            case let .zoom(clip): if let group = clip.movementGroupID { movements.insert(group) }
            case let .screen(clip): if let group = clip.groupID { screenGroups.insert(group) }
            case let .camera(clip): if let group = clip.groupID { cameraGroups.insert(group) }
            default: break
            }
        }
        let newGroups = Dictionary(uniqueKeysWithValues: screenGroups.intersection(cameraGroups).union(movements).map { ($0, UUID()) })
        do {
            for item in copied.items {
                if case .primary = item.payload { continue }
                try Task.checkCancellation()
                let time = start + (item.start - first.start)
                let length = item.payload.duration
                guard time.isFinite, length.isFinite, time >= 0, length > 0,
                      time + length <= end + 0.000_001 else { throw EditorClipPasteError.insufficientSpace }
                let selection = try await appendTimedClip(item, at: time, to: &timeline, store: store, context: context,
                                                          newGroups: newGroups, imports: &imports)
                pasted.append(selection)
            }
            try Task.checkCancellation()
            timeline.isolateCopiedVideoAudio(ids: Set(pasted.compactMap {
                switch $0 {
                case let .primarySegment(id), let .videoClip(id), let .audioClip(id): id
                default: nil
                }
            }))
            try finishPlacement(in: &timeline, selections: pasted, includePredecessor: true,
                                defaultTransition: store.project.motion.defaultZoomTransitionDuration)
            let destination = context.hostActions.projectPackageURL()
            let titles = copied.items.compactMap { item -> AnimationClip? in
                guard case let .animation(clip) = item.payload, clip.isDesignedTitle else { return nil }
                return clip
            }
            if !titles.isEmpty, copied.sessionID != store.sessionID,
               copied.projectURL == nil || copied.projectURL != destination?.standardizedFileURL {
                guard let source = copied.projectURL, let destination else {
                    throw ProjectAssetTransferError.unavailableProject
                }
                // Validate every page and its sound before publishing any. Do
                // not suspend between publication, timeline commit and rollback:
                // another paste could start using one of the same content hashes.
                let batch = try await Task.detached(priority: .userInitiated) {
                    var pages = Set<String>()
                    return try titles.compactMap { clip -> TitleSceneAssets? in
                        guard pages.insert(clip.sourcePath + "|" + (clip.soundtrack?.path ?? "")).inserted else { return nil }
                        return try TitleSceneAssets(copying: clip, from: source)
                    }
                }.value
                try Task.checkCancellation()
                guard context.hostActions.projectPackageURL() == destination, store.project.timeline == before else {
                    throw EditorClipPasteError.changedDuringImport
                }
                for assets in batch { publishedTitles += try assets.publish(in: destination) }
            }
            guard store.project.timeline == before else { throw EditorClipPasteError.changedDuringImport }
            try store.replaceTimeline(with: timeline, actionName: mode.label)
            store.selection = pasted.first
            return (pasted, start)
        } catch {
            for file in publishedTitles { try? FileManager.default.removeItem(at: file.url) }
            for asset in imports { try? await context.projectAssetTransfer.discard(asset) }
            throw error
        }
    }

    private func appendTimedClip(_ item: EditorCopiedSelection.Item, at time: TimeInterval,
                                 to timeline: inout ProjectTimeline, store: EditorStore, context: EditorSessionContext,
                                 newGroups: [UUID: UUID], imports: inout [ImportedProjectOverlayAsset]) async throws -> EditorSelection {
        let id = UUID()
        switch item.payload {
        case .primary: throw ProjectTimelineEditingError.invalidSourceSequence
        case var .zoom(clip):
            clip.id = id
            clip.movementGroupID = clip.movementGroupID.flatMap { newGroups[$0] }
            clip.startTime = time
            clip.endTime = time + item.payload.duration
            timeline.zoomClips.append(clip)
            return .zoom(id)
        case var .screen(clip):
            clip.id = id
            clip.groupID = clip.groupID.flatMap { newGroups[$0] }
            clip.timing.startTime = time
            timeline.screenMotionClips.append(clip)
            return .screenMotion(id)
        case var .camera(clip):
            guard context.media.camera != nil || store.project.sources.contains(where: { $0.media.camera != nil })
            else { throw EditorClipPasteError.unavailableCamera }
            clip.id = id
            clip.groupID = clip.groupID.flatMap { newGroups[$0] }
            clip.timing.startTime = time
            timeline.cameraMotionClips.append(clip)
            return .cameraMotion(id)
        case var .screenEffect(clip):
            clip.id = id
            clip.timing.startTime = time
            timeline.screenEffectClips.append(clip)
            return .screenEffect(id)
        case var .mosaic(clip):
            clip.id = id
            clip.timing.startTime = time
            timeline.mosaicClips.append(clip)
            return .mosaic(id)
        case var .sticker(clip):
            guard let sourceURL = item.stickerSourceURL, sourceURL.isFileURL,
                  FileManager.default.fileExists(atPath: sourceURL.path) else { throw EditorClipPasteError.unavailableImage }
            let destinationURL = context.projectAssetURL(for: clip.relativePath)
            if destinationURL?.standardizedFileURL != sourceURL.standardizedFileURL {
                let asset = try await context.projectAssetTransfer.importOverlayAsset(from: sourceURL)
                imports.append(asset)
                clip.relativePath = asset.relativePath
            }
            clip.id = id
            clip.timing.startTime = time
            clip.layerIndex = timeline.visualLayer(for: clip.timing)
            timeline.stickerClips.append(clip)
            return .sticker(id)
        case var .animation(clip):
            clip.id = id
            clip.timing.startTime = time
            clip.layerIndex = timeline.visualLayer(for: clip.timing)
            timeline.animationClips.append(clip)
            return .animation(id)
        case var .audio(clip):
            clip.id = id
            clip.timing.startTime = time
            timeline.audioClips.append(clip)
            return .audioClip(id)
        case var .subtitle(cue):
            cue.id = id
            cue.timing.startTime = time
            timeline.subtitleCues.append(cue)
            return .subtitle(id)
        case var .video(clip):
            clip.id = id
            clip.timing.startTime = time
            clip.layerIndex = timeline.visualLayer(for: clip.timing)
            timeline.videoClips.append(clip)
            return .videoClip(id)
        }
    }

    /// Preserve exact authored edges before quantizing an ordinary insertion
    /// to frames. Source cuts and retiming can leave valid fractional edges.
    private func insertionTime(for payload: EditorClipPayload, in timeline: ProjectTimeline,
                               proposed: TimeInterval, outputDuration: TimeInterval,
                               span: TimeInterval, frameDuration: TimeInterval, edgeTolerance: TimeInterval) -> TimeInterval {
        guard proposed.isFinite, frameDuration.isFinite, frameDuration > 0 else { return proposed }
        let intervals: [(start: TimeInterval, end: TimeInterval)]
        let exclusive: Bool
        switch payload {
        case .primary: return proposed
        case .zoom:
            intervals = timeline.zoomClips.map { ($0.startTime, $0.endTime) }; exclusive = true
        case .screen:
            intervals = timeline.screenMotionClips.map { ($0.timing.startTime, $0.timing.endTime) }; exclusive = true
        case .camera:
            intervals = timeline.cameraMotionClips.map { ($0.timing.startTime, $0.timing.endTime) }; exclusive = true
        case .screenEffect:
            intervals = timeline.screenEffectClips.map { ($0.timing.startTime, $0.timing.endTime) }; exclusive = false
        case .mosaic:
            intervals = timeline.mosaicClips.map { ($0.timing.startTime, $0.timing.endTime) }; exclusive = false
        case .sticker:
            intervals = timeline.stickerClips.map { ($0.timing.startTime, $0.timing.endTime) }; exclusive = false
        case .animation:
            intervals = timeline.animationClips.map { ($0.timing.startTime, $0.timing.endTime) }; exclusive = false
        case .audio:
            intervals = timeline.audioClips.map { ($0.timing.startTime, $0.timing.endTime) }; exclusive = false
        case .subtitle:
            intervals = timeline.subtitleCues.map { ($0.timing.startTime, $0.timing.endTime) }; exclusive = true
        case .video:
            intervals = timeline.videoClips.map { ($0.timing.startTime, $0.timing.endTime) }; exclusive = false
        }
        let length = payload.duration
        let tolerance = max(edgeTolerance, frameDuration / 2)
        // Either append at an existing end, or fit the full duplicate directly
        // before the next start. Never choose a nearby but occupied candidate.
        var candidates: [TimeInterval] = [0, outputDuration - span]
        for interval in intervals {
            candidates.append(interval.end)
            candidates.append(interval.start - length)
        }
        let target = candidates.filter { start in
            start.isFinite && start >= 0 && start + span <= outputDuration + 0.000_001
                && abs(start - proposed) <= tolerance
                && (!exclusive || !intervals.contains { start < $0.end - 0.000_001 && start + length > $0.start + 0.000_001 })
        }.min { abs($0 - proposed) < abs($1 - proposed) }
        if let target { return target }
        return (proposed / frameDuration).rounded() * frameDuration
    }

    private func preservePlacement(of target: TransitionTiming, in copied: inout TransitionTiming) {
        copied.startTime = target.startTime
        copied.duration = target.duration
        copied.leadInDuration = copied.preferredLeadInDuration ?? copied.leadInDuration
        copied.returnDuration = copied.preferredReturnDuration ?? copied.returnDuration
        copied.preferredLeadInDuration = copied.leadInDuration
        copied.preferredReturnDuration = copied.returnDuration
        copied.leadInProgressOffset = 0
        copied.returnProgressOffset = 0
    }

    // Fit only the effective return window at the newly affected junction.
    // Keep requested duration, all main clip bounds and the neighbour's target.
    private func finishPlacement(in timeline: inout ProjectTimeline, selections: [EditorSelection],
                                 includePredecessor: Bool, defaultTransition: TimeInterval) throws {
        var zoom: Set<UUID> = [], screen: Set<UUID> = [], camera: Set<UUID> = [], subtitles: Set<UUID> = []
        for selection in selections {
            switch selection {
            case let .zoom(id): zoom.insert(id)
            case let .screenMotion(id): screen.insert(id)
            case let .cameraMotion(id): camera.insert(id)
            case let .subtitle(id): subtitles.insert(id)
            default: break
            }
        }
        func affected(_ left: UUID, _ right: UUID, in ids: Set<UUID>) -> Bool {
            ids.contains(left) || (includePredecessor && ids.contains(right))
        }
        if !zoom.isEmpty {
            timeline.zoomClips.sort { $0.startTime < $1.startTime }
            for i in timeline.zoomClips.indices.dropLast() where affected(timeline.zoomClips[i].id, timeline.zoomClips[i + 1].id, in: zoom) {
                let gap = timeline.zoomClips[i + 1].startTime - timeline.zoomClips[i].endTime
                if gap < -0.000_001 { throw EditorClipPasteError.occupiedLane }
                if gap > ZoomInterpolator.adjacencyTolerance, gap < timeline.zoomClips[i].exitDuration {
                    timeline.zoomClips[i].preserveTransitionIntent(defaultTransition: defaultTransition)
                    timeline.zoomClips[i].exitDuration = gap
                }
            }
        }
        func fitMotion<C: Identifiable>(_ clips: inout [C], timing: WritableKeyPath<C, TransitionTiming>,
                                        ids: Set<UUID>) throws where C.ID == UUID {
            guard !ids.isEmpty else { return }
            clips.sort { $0[keyPath: timing].startTime < $1[keyPath: timing].startTime }
            for i in clips.indices.dropLast() where affected(clips[i].id, clips[i + 1].id, in: ids) {
                let gap = clips[i + 1][keyPath: timing].startTime - clips[i][keyPath: timing].endTime
                if gap < -0.000_001 { throw EditorClipPasteError.occupiedLane }
                fitReturn(&clips[i][keyPath: timing], gap: gap, defaultTransition: defaultTransition)
            }
        }
        try fitMotion(&timeline.screenMotionClips, timing: \.timing, ids: screen)
        try fitMotion(&timeline.cameraMotionClips, timing: \.timing, ids: camera)
        if !subtitles.isEmpty {
            // Imported cues may already overlap. Preserve overlaps within the
            // copied material, while protecting every existing destination cue.
            timeline.subtitleCues.sort { $0.timing.startTime < $1.timing.startTime }
            var existingEnd = -TimeInterval.infinity, pastedEnd = -TimeInterval.infinity
            for cue in timeline.subtitleCues {
                let isPasted = subtitles.contains(cue.id)
                if cue.timing.startTime < (isPasted ? existingEnd : pastedEnd) - 0.000_001 {
                    throw EditorClipPasteError.occupiedLane
                }
                if isPasted { pastedEnd = max(pastedEnd, cue.timing.endTime) }
                else { existingEnd = max(existingEnd, cue.timing.endTime) }
            }
        }
    }

    private func fitReturn(_ timing: inout TransitionTiming, gap: TimeInterval, defaultTransition: TimeInterval) {
        if gap > ZoomInterpolator.adjacencyTolerance, gap < timing.returnDuration {
            timing.preserveTransitionIntent(defaultTransition: defaultTransition)
            timing.returnDuration = gap
        }
    }

    private func copiedSelection() -> EditorCopiedSelection? {
        let changeCount = pasteboard.changeCount
        if cachedChangeCount != changeCount {
            cachedChangeCount = changeCount
            cachedSelection = readSelection()
        }
        return cachedSelection
    }

    private func readSelection() -> EditorCopiedSelection? {
        let decoder = JSONDecoder()
        if let data = pasteboard.data(forType: pasteboardType), data.count <= maximumPayloadSize,
           let snapshot = try? decoder.decode(EditorCopiedSelection.self, from: data), !snapshot.items.isEmpty {
            return snapshot
        }
        guard let data = pasteboard.data(forType: legacyType), data.count <= maximumPayloadSize,
              let clip = try? decoder.decode(LegacyEditorCopiedClip.self, from: data) else { return nil }
        return .init(items: [.init(start: 0, payload: clip.payload, stickerSourceURL: clip.stickerSourceURL)],
                     projectURL: clip.projectURL, sessionID: clip.sessionID)
    }
}

extension EditorTimelineView {
    var clipboardInsertionTime: TimeInterval {
        guard let window = timelineScrollView?.window else {
            return playbackController.outputTime
        }
        return clipboardTime(at: window.mouseLocationOutsideOfEventStream, in: window)
            ?? playbackController.outputTime
    }

    /// Read the physical pointer when the command runs: the last mouse-moved
    /// event can be stale after the pointer leaves the editor window.
    func clipboardTime(at windowPoint: NSPoint, in window: NSWindow?) -> TimeInterval? {
        guard !editorStore.cropPresentation.isActive,
              let scrollView = timelineScrollView, window === scrollView.window else { return nil }
        let point = scrollView.convert(windowPoint, from: nil)
        guard scrollView.visibleRect.contains(point), scrollView.bounds.contains(point) else { return nil }
        let contentX = point.x - scrollView.bounds.minX + scrollView.timelineVisibleMediaRect.minX
        return EditorTimelineMath.clampedTime(
            atX: Double(contentX), width: Double(max(timelineContentWidth, 1)), duration: timelineDuration)
    }

    func timelineCopyTargets(clicked: EditorSelection? = nil) -> Set<EditorSelection> {
        guard clicked != nil || hasTimelineClipSelection else { return [] }
        return Self.timelineCopyTargets(focus: editorStore.selection, items: multiSelection,
                                        primaryIDs: selectedPrimarySegmentIDs, clicked: clicked)
    }

    static func timelineCopyTargets(focus: EditorSelection?, items: Set<EditorSelection>,
                                    primaryIDs: Set<UUID>, clicked: EditorSelection?) -> Set<EditorSelection> {
        var targets = items.union(primaryIDs.map(EditorSelection.primarySegment))
        if targets.isEmpty, let focus, EditorClipClipboard.isClip(focus) { targets.insert(focus) }
        if let clicked, !targets.contains(clicked) { return [clicked] }
        return targets
    }

    func copyTimelineClips(_ targets: Set<EditorSelection>) {
        do {
            try clipClipboard.copy(from: editorStore, selections: targets, context: context)
            let message: String
            if targets.count > 1 {
                message = String(format: appLocalized("已复制 %d 个片段"), targets.count)
            } else {
                let shortcut = editorStore.shortcuts.shortcutLabel(for: .pasteAttributes)
                if case .primarySegment? = targets.first {
                    message = String(format: appLocalized("已复制画面 · %@ 选择要粘贴的属性"), shortcut)
                } else {
                    message = String(format: appLocalized("已复制片段 · %@ 粘贴属性"), shortcut)
                }
            }
            attributeNotice = (UUID(), message, appLocalized("已复制"))
        } catch { onError(error.localizedDescription) }
    }

    func pasteTimelineAttributes(_ selection: EditorSelection?, only attribute: PrimaryClipAttribute? = nil) {
        do {
            guard pendingAttributePaste == nil else { return }
            let targets = timelineCopyTargets(clicked: selection)
            guard let request = try clipClipboard.attributeRequest(for: editorStore, selections: targets) else {
                let hint = clipClipboard.attributePaste(in: targets).hint ?? appLocalized("请重新复制画面片段")
                attributeNotice = (UUID(), hint, hint)
                return
            }
            if let attribute {
                confirmAttributePaste(request, groups: [.primary(attribute)])
            } else {
                pendingAttributePaste = request
            }
        } catch { onError(error.localizedDescription) }
    }

    func confirmAttributePaste(_ request: AttributePasteRequest, groups: Set<ClipAttributeGroup>) {
        pendingAttributePaste = nil
        guard !groups.isEmpty else { return }
        do {
            let revision = editorStore.revision
            let count = try clipClipboard.pasteAttributes(into: editorStore, request: request, groups: groups,
                                                         projectURL: context.hostActions.projectPackageURL())
            let attribute = groups.count == 1 ? groups.first : nil
            if editorStore.revision == revision {
                attributeNotice = (UUID(), appLocalized("所选片段的属性已一致"), appLocalized("属性已一致"))
            } else {
                let message: String
                if count == 1 {
                    message = attribute.map { String(format: appLocalized("已粘贴「%@」"), $0.title) } ?? appLocalized("已粘贴属性")
                } else if let attribute {
                    message = String(format: appLocalized("已向 %d 个片段粘贴「%@」"), count, attribute.title)
                } else {
                    message = String(format: appLocalized("已向 %d 个片段粘贴属性"), count)
                }
                attributeNotice = (UUID(), message, String(format: appLocalized("已粘贴到 %d 段"), count))
            }
        } catch { onError(error.localizedDescription) }
    }

    var canDuplicateTimelineClips: Bool {
        clipPasteTask == nil && hasTimelineClipSelection
    }

    func duplicateTimelineClips(clicked: EditorSelection? = nil) {
        let targets = timelineCopyTargets(clicked: clicked)
        guard !targets.isEmpty else { return }
        placeTimelineClips(.duplicate(targets))
    }

    func cutTimelineClips() {
        let targets = timelineCopyTargets()
        guard !targets.isEmpty, canRemoveCurrentTimelineSelection, selectedCameraSyncAnchorID == nil,
              groupSelectionCount > 1 || editorStore.selection.map({ targets == [$0] }) == true else { return }
        do {
            let write = try clipClipboard.prepareCopy(from: editorStore, selections: targets, context: context)
            let primary = Set(targets.compactMap { item -> UUID? in
                if case let .primarySegment(id) = item { return id }
                return nil
            })
            let timeline = try removingSelection(items: targets, primary: primary, keepLast: false)
            guard let command = ProjectCommand.replacingTimeline(in: editorStore.project, with: timeline) else { return }
            try editorStore.apply(command, actionName: appLocalized("剪切"), registersUndo: true, beforePublish: write)
            clearTimelineSelection()
            if !primary.isEmpty, let map = timelineMap {
                seekTimeline(to: min(playbackTime, map.outputDuration))
            }
        } catch { onError(error.localizedDescription) }
    }

    func pasteTimelineClip(at time: TimeInterval) {
        placeTimelineClips(.paste(time))
    }

    private enum Placement {
        case paste(TimeInterval)
        case duplicate(Set<EditorSelection>)
    }

    private func placeTimelineClips(_ placement: Placement) {
        guard clipPasteTask == nil else { return }
        let duration = timelineDuration
        let edgeTolerance = isSnappingEnabled ? 7 * duration / Double(max(timelineContentWidth, 1)) : 0
        playbackController.pause()
        clipPasteTask = Task { @MainActor in
            defer { clipPasteTask = nil }
            do {
                let result: (selections: [EditorSelection], startTime: TimeInterval)?
                switch placement {
                case .paste(let time):
                    result = try await clipClipboard.pasteClip(
                        into: editorStore, context: context, at: time, outputDuration: duration,
                        frameDuration: timelineFrameDuration, edgeTolerance: edgeTolerance)
                case .duplicate(let targets):
                    result = try await clipClipboard.duplicate(
                        targets, in: editorStore, context: context, outputDuration: duration)
                }
                guard let pasted = result else { return }
                selectedPrimarySegmentIDs = Set(pasted.selections.compactMap {
                    if case let .primarySegment(id) = $0 { return id }
                    return nil
                })
                multiSelection = pasted.selections.count > 1 ? Set(pasted.selections.filter(Self.isGroupSelectable)) : []
                revealTimelineTracks(pasted.selections)
                playbackController.seek(to: pasted.startTime, pausing: true)
                scrollTimelineToEndpointIfNeeded(pasted.startTime)
            } catch is CancellationError { }
            catch { onError(error.localizedDescription) }
        }
    }

    func revealTimelineTracks(_ selections: [EditorSelection]) {
        var lanes: Set<TimelinePostLane> = []
        var stickers = Set<UUID>()
        var motion: EditorTimelineTrackVisibility = []
        for selection in selections {
            switch selection {
            case .zoom, .zoomTrack: motion.insert(.zoom)
            case .screenMotion, .screenMotionTrack: motion.insert(.screenMotion)
            case .cameraMotion: motion.insert(.cameraMotion)
            case .screenEffect, .mosaic: lanes.insert(.effects)
            case let .sticker(id): stickers.insert(id)
            case let .animation(id):
                let title = editorStore.project.timeline.animationClips.first { $0.id == id }?.titleSceneID != nil
                lanes.insert(title ? .titles : .layers)
            case .videoClip: lanes.insert(.layers)
            case .audioClip: lanes.insert(.audio)
            case .subtitle: lanes.insert(.subtitles)
            default: break
            }
        }
        if !stickers.isEmpty {
            for sticker in editorStore.project.timeline.stickerClips where stickers.contains(sticker.id) {
                lanes.insert(sticker.titleCard == nil ? .layers : .titles)
            }
        }
        if lanes.contains(.effects) { motion.insert(.overlays) }
        var openGroups = Set(lanes.map(\.rawValue))
        if lanes.contains(.titles) { openGroups.insert(TimelinePostLane.layers.rawValue) }
        if !motion.isEmpty { openGroups.insert(Self.motionGroupKey) }
        let folded = collapsedLaneGroups
        withAnimation(SpringMotion.settle) {
            if !motion.isSubset(of: visibleTracks) { visibleTracks.formUnion(motion) }
            for lane in lanes where lane != .effects && isPostLaneHidden(lane) {
                setPostLane(lane, visible: true)
            }
            if !folded.isDisjoint(with: openGroups) {
                collapsedTimelineGroupsRaw = folded.subtracting(openGroups).sorted().joined(separator: ",")
            }
            if lanes.contains(.layers) || lanes.contains(.titles) { showsAllOverlayLayers = true }
        }
    }

    @ViewBuilder func clipClipboardMenu(for selection: EditorSelection) -> some View {
        Button("复制片段") { copyTimelineClips(timelineCopyTargets(clicked: selection)) }
            .keyboardShortcut(editorStore.shortcuts[.copy].shortcut)
        Button(appLocalized("制作副本")) { duplicateTimelineClips(clicked: selection) }
            .keyboardShortcut(editorStore.shortcuts[.duplicate].shortcut)
        Button("粘贴片段") { pasteTimelineClip(at: clipboardContextTime ?? clipboardInsertionTime) }
            .keyboardShortcut(editorStore.shortcuts[.paste].shortcut)
            .disabled(!clipClipboard.hasClip)
        let paste = clipClipboard.attributePaste(in: timelineCopyTargets(clicked: selection))
        Button(paste.menuTitle) { pasteTimelineAttributes(selection) }
            .keyboardShortcut(editorStore.shortcuts[.pasteAttributes].shortcut)
            .disabled(paste.targets.isEmpty)
        if case .primarySegment? = paste.targets.first {
            Menu(appLocalized("仅粘贴")) {
                ForEach(PrimaryClipAttribute.allCases, id: \.self) { attribute in
                    Button(attribute.title) { pasteTimelineAttributes(selection, only: attribute) }
                }
            }
        }
        let targets = timelineCopyTargets(clicked: selection)
        if editorStore.canSaveTitle(targets) {
            Button(appLocalized("存为标题模板…")) { editorStore.saveTitleSelection(targets) }
        }
        previewMenu(clicked: selection)
    }
}
