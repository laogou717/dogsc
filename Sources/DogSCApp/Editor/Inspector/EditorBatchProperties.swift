import Foundation
import RecorderCore

/// A field is read across the selected objects and written back to those
/// same IDs. Never copy an entire "representative" clip over its peers.
struct EditorBatchField<Value> {
    let read: (RecorderProject) -> [Value]
    let write: (inout RecorderProject, Value) -> Void

    static func combined(_ fields: Self...) -> Self {
        Self(read: { project in fields.flatMap { $0.read(project) } },
             write: { project, value in
                 for field in fields { field.write(&project, value) }
             })
    }
}

struct EditorBatchClips<Clip: Identifiable> where Clip.ID == UUID {
    let items: Set<EditorSelection>
    let path: WritableKeyPath<ProjectTimeline, [Clip]>
    let selection: (UUID) -> EditorSelection

    func clips(in timeline: ProjectTimeline) -> [Clip] {
        timeline[keyPath: path].filter { items.contains(selection($0.id)) }
    }

    func field<Value>(_ key: WritableKeyPath<Clip, Value>,
                      resolve: @escaping (Clip, Value) -> Value = { _, value in value }) -> EditorBatchField<Value> {
        EditorBatchField(read: { project in clips(in: project.timeline).map { $0[keyPath: key] } },
                         write: { project, value in
            var array = project.timeline[keyPath: path]
            for index in array.indices where items.contains(selection(array[index].id)) {
                array[index][keyPath: key] = resolve(array[index], value)
            }
            project.timeline[keyPath: path] = array
        })
    }
}

struct EditorBatchProperties {
    let items: Set<EditorSelection>
    var recordingDuration: TimeInterval?

    var primaryIDs: Set<UUID> {
        Set(items.compactMap { if case let .primarySegment(id) = $0 { id } else { nil } })
    }

    func primary(in project: RecorderProject) -> [RecordingSegment] {
        let ids = primaryIDs
        switch project.timeline.sourceSequence {
        case .fullRecording:
            guard ids.contains(TimelineMap.fullRecordingSegmentID), let recordingDuration,
                  recordingDuration.isFinite, recordingDuration > 0 else { return [] }
            return [.init(id: TimelineMap.fullRecordingSegmentID, sourceStart: 0, sourceDuration: recordingDuration)]
        case .edited(let segments): return segments.filter { ids.contains($0.id) }
        }
    }

    func scene<Value>(_ key: WritableKeyPath<SegmentSceneStyle, Value>,
                      framed: Bool = false, recordingsOnly: Bool = false) -> EditorBatchField<Value> {
        let ids = primaryIDs
        func style(_ part: RecordingSegment, _ project: RecorderProject) -> SegmentSceneStyle {
            part.sceneStyle ?? SegmentSceneStyle(project: project.sceneProject(for: part))
        }
        func applies(_ part: RecordingSegment) -> Bool {
            ids.contains(part.id) && (!recordingsOnly || part.media == nil)
        }
        return EditorBatchField(read: { project in
            primary(in: project).filter(applies).map { style($0, project)[keyPath: key] }
        }, write: { project, value in
            var segments: [RecordingSegment]
            switch project.timeline.sourceSequence {
            case .fullRecording:
                segments = primary(in: project)
                guard segments.contains(where: applies) else { return }
            case .edited(let existing): segments = existing
            }
            for index in segments.indices where applies(segments[index]) {
                var next = style(segments[index], project)
                next[keyPath: key] = value
                segments[index].sceneStyle = next
                if framed, segments[index].media != nil { segments[index].media?.usesFrameStyle = true }
            }
            project.timeline.sourceSequence = .edited(segments)
        })
    }

    func audio<Value>(_ key: WritableKeyPath<PrimarySegmentAudioOverrides, Value?>,
                      fallback: KeyPath<AudioStyle, Value>) -> EditorBatchField<Value> {
        EditorBatchField(read: { project in
            primary(in: project).map {
                project.timeline.primarySegmentAudioOverrides[$0.id]?[keyPath: key] ?? project.audio[keyPath: fallback]
            }
        }, write: { project, value in
            for clip in primary(in: project) {
                var mix = project.timeline.primarySegmentAudioOverrides[clip.id] ?? .init()
                mix[keyPath: key] = value
                project.timeline.primarySegmentAudioOverrides[clip.id] = mix
            }
        })
    }

    var stickers: EditorBatchClips<StickerClip> { .init(items: items, path: \.stickerClips, selection: EditorSelection.sticker) }
    var animations: EditorBatchClips<AnimationClip> { .init(items: items, path: \.animationClips, selection: EditorSelection.animation) }
    var videos: EditorBatchClips<VideoClip> { .init(items: items, path: \.videoClips, selection: EditorSelection.videoClip) }
    var sounds: EditorBatchClips<AudioClip> { .init(items: items, path: \.audioClips, selection: EditorSelection.audioClip) }
    var zooms: EditorBatchClips<ZoomAnimationClip> { .init(items: items, path: \.zoomClips, selection: EditorSelection.zoom) }
    var screens: EditorBatchClips<ScreenMotionClip> { .init(items: items, path: \.screenMotionClips, selection: EditorSelection.screenMotion) }
    var cameras: EditorBatchClips<CameraMotionClip> { .init(items: items, path: \.cameraMotionClips, selection: EditorSelection.cameraMotion) }
    var mosaics: EditorBatchClips<MosaicClip> { .init(items: items, path: \.mosaicClips, selection: EditorSelection.mosaic) }
    var effects: EditorBatchClips<ScreenEffectClip> { .init(items: items, path: \.screenEffectClips, selection: EditorSelection.screenEffect) }

    var visualWidth: EditorBatchField<Double> {
        .combined(stickers.field(\.width), animations.field(\.width), videos.field(\.width))
    }

    var visualOpacity: EditorBatchField<Double> {
        .combined(stickers.field(\.opacity), animations.field(\.opacity), videos.field(\.opacity))
    }

    var visualX: EditorBatchField<Double> {
        .combined(stickers.field(\.position.x), animations.field(\.position.x), videos.field(\.position.x))
    }

    var visualY: EditorBatchField<Double> {
        .combined(stickers.field(\.position.y), animations.field(\.position.y), videos.field(\.position.y))
    }
}

extension EditorBatchProperties {
    func lens<Value>(_ key: WritableKeyPath<RecordingLens, Value>) -> EditorBatchField<Value> {
        EditorBatchField(read: { project in
            effects.clips(in: project.timeline).map { project.rangeLens($0)[keyPath: key] }
        }, write: { project, value in
            for index in project.timeline.screenEffectClips.indices {
                let clip = project.timeline.screenEffectClips[index]
                guard items.contains(.screenEffect(clip.id)) else { continue }
                let base = project.rangeLens(clip)
                var edited = base
                edited[keyPath: key] = value
                project.timeline.screenEffectClips[index].lens = clip.applying(edited, over: base)
            }
        })
    }
}

extension EditorBatchClips where Clip == AudioClip {
    func fade(_ key: WritableKeyPath<AudioClip, TimeInterval>) -> EditorBatchField<TimeInterval> {
        field(key) { clip, seconds in min(clip.timing.duration, max(0, seconds)) }
    }
}

extension ZoomAnimationClip {
    /// Match the single-clip focus map. Changing either axis fixes the
    /// authored point, while changing magnification alone keeps tracking.
    var batchFocus: NormalizedPoint {
        get { focus }
        set {
            focus = newValue.constrained(to: ZoomViewportTransform.focusEdgeInset)
            origin = .manual
        }
    }
}

extension CanvasStyle {
    /// A mockup uses its own content radius. Editing the plain canvas
    /// radius only would leave those selections visually unchanged.
    var batchContentRadius: Double {
        get { screenFrame == .none ? cornerRadius : screenFrameContentCornerRadius ?? screenFrame.defaultContentCornerRadius }
        set {
            if screenFrame == .none { cornerRadius = newValue }
            else { screenFrameContentCornerRadius = newValue }
        }
    }
}
