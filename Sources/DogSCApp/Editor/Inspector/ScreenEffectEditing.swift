import RecorderCore
import SwiftUI

extension RecordingLens {
    /// A creation preference is a sparse patch. In particular, false is a
    /// real override. Never freeze the parent scene's texture or tracking.
    func updatingShotDefaults(from value: Self, fields: LensComponents) -> Self {
        var patch = value
        patch.overrides = fields.intersection([.focus, .vignette])
        var next = patch.resolved(over: self)
        next.overrides = (overrides ?? []).union(patch.overrides ?? [])
        return next
    }
}

extension ProjectTimeline {
    /// Older documents have no edit order. Recover a field only when all
    /// explicit choices agree. Inherited looks and legacy full-lens copies
    /// are not evidence of a deliberate choice.
    var consistentShotEffects: RecordingLens? {
        var result = RecordingLens()
        var conflicts: LensComponents = []
        func observe(_ lens: RecordingLens?) {
            guard let lens, let explicit = lens.overrides else { return }
            let fields = explicit.intersection([.focus, .vignette])
            conflicts.formUnion(result.editedComponents(from: lens)
                .intersection(result.overrides ?? []).intersection(fields))
            result = result.updatingShotDefaults(from: lens, fields: fields)
        }
        for shot in zoomClips where shot.target == .recording { observe(shot.lensOverride) }
        for shot in screenMotionClips { observe(shot.lensOverride) }
        let fields = (result.overrides ?? []).subtracting(conflicts)
        return fields.isEmpty ? nil : RecordingLens().updatingShotDefaults(from: result, fields: fields)
    }

    mutating func forgetShotEffects(_ fields: LensComponents) {
        let reset = fields.intersection([.focus, .vignette])
        guard !reset.isEmpty else { return }
        let current = shotCreationLens ?? consistentShotEffects
        let saved = current?.overrides ?? []
        // A reset must also survive reopening an older project where the
        // remaining shots would suddenly agree once this override is removed.
        guard !saved.isDisjoint(with: reset) || (shotCreationLens == nil && (
            zoomClips.contains { $0.target == .recording && $0.lensOverride?.overrides?.isDisjoint(with: reset) == false }
            || screenMotionClips.contains { $0.lensOverride?.overrides?.isDisjoint(with: reset) == false }
        )) else { return }
        shotCreationLens = RecordingLens().updatingShotDefaults(from: current ?? RecordingLens(),
                                                                fields: saved.subtracting(reset))
    }
}

extension EditorStore {
    var lensForNewShot: RecordingLens? {
        guard let lens = project.timeline.shotCreationLens ?? openingShotEffects,
              lens.overrides?.isEmpty == false else { return nil }
        return lens
    }
}

enum ScreenEffectTarget: Equatable {
    case programme
    case segment
    case shot(EditorSelection)
    case range(UUID)

    var command: EditorInteractionCommandScope {
        switch self {
        case .programme: .project
        case .segment: .motion
        case .range, .shot: .selection
        }
    }
}

extension ScreenEffectClip {
    var displayName: String {
        var labels: [String] = []
        if components.contains(.texture), lens.texture != .none { labels.append(lens.texture.label) }
        if components.contains(.focus), lens.usesDiagonalFocus { labels.append(appLocalized("景深虚化")) }
        if components.contains(.vignette), lens.vignetteEnabled { labels.append(appLocalized("暗角")) }
        return labels.isEmpty ? appLocalized("画面效果") : labels.joined(separator: " · ")
    }
}

extension RecorderProject {
    /// A programme edit includes occurrences with an independent background
    /// or frame. Only the changed effect travels, never their motion or crop.
    mutating func applyProgrammeEffects(_ lens: RecordingLens) {
        let old = motion.lens
        let fields = lens.editedComponents(from: old).intersection(.appearance)
        guard !fields.isEmpty || lens.effectScope != old.effectScope else { return }
        timeline.forgetShotEffects(fields)
        var change = lens
        change.overrides = fields
        func apply(_ target: inout RecordingLens) {
            target = change.resolved(over: target)
            target.effectScope = lens.effectScope
        }
        apply(&motion.lens)
        if case var .edited(segments) = timeline.sourceSequence {
            for i in segments.indices where segments[i].sceneStyle != nil {
                apply(&segments[i].sceneStyle!.motion.lens)
            }
            timeline.sourceSequence = .edited(segments)
        }
    }

    func rangeLens(_ clip: ScreenEffectClip) -> RecordingLens {
        let scene = timeline.recordingSegment(atOutputTime: clip.timing.startTime)?.sceneStyle?.motion.lens ?? motion.lens
        return clip.lens.resolved(over: scene.effectScope == .whole ? scene : RecordingLens())
    }
}

extension EditorStore {
    /// Centre a short region on the frame the user is looking at. Selecting
    /// the scope again reopens that region instead of stacking duplicates.
    @discardableResult
    func selectScreenEffect(at time: Double, duration: Double) throws -> UUID? {
        guard duration > 0, duration.isFinite, time.isFinite else { return nil }
        let t = min(max(0, time), duration.nextDown)
        let clips = project.timeline.screenEffectClips
        if let existing = clips.last(where: { $0.timing.contains(t) }) {
            selection = .screenEffect(existing.id)
            return existing.id
        }
        let left = clips.map(\.timing.endTime).filter { $0 <= t }.max() ?? 0
        let right = clips.map(\.timing.startTime).filter { $0 > t }.min() ?? duration
        let length = min(3, right - left)
        guard length > 0 else { return nil }
        let start = max(left, min(t - length / 2, right - length))
        return try addScreenEffect(.init(startTime: start, duration: length))
    }

    @discardableResult
    func addScreenEffect(_ timing: OverlayTiming) throws -> UUID {
        var timeline = project.timeline
        var lens = RecordingLens()
        lens.overrides = []
        let clip = ScreenEffectClip(timing: timing, lens: lens)
        timeline.screenEffectClips.append(clip)
        try replaceTimeline(with: timeline, actionName: "添加画面效果")
        selection = .screenEffect(clip.id)
        return clip.id
    }
}

@MainActor
func editorScreenEffectBinding(store: EditorStore, target: ScreenEffectTarget,
                               onError: @escaping (String) -> Void) -> Binding<RecordingLens> {
    let action = "调整画面效果"
    let binding: Binding<RecordingLens>
    switch target {
    case .shot(let selection):
        return editorShotLensBinding(store: store, selection: selection, actionName: action, onError: onError)
    case .range(let id):
        return editorTimelineBinding(store: store, selection: .screenEffect(id), get: { timeline in
            guard let clip = timeline.screenEffectClips.first(where: { $0.id == id }) else { return RecordingLens() }
            return store.previewProject.rangeLens(clip)
        }, set: { timeline, value in
            guard let index = timeline.screenEffectClips.firstIndex(where: { $0.id == id }) else { return }
            let clip = timeline.screenEffectClips[index]
            timeline.screenEffectClips[index].lens = clip.applying(value, over: store.previewProject.rangeLens(clip))
        }, actionName: action, onError: onError)
    case .segment:
        binding = editorMotionBinding(store: store, keyPath: \.lens, actionName: action, onError: onError)
    case .programme:
        binding = Binding(get: { store.previewProject.motion.lens }, set: { value in
            if store.interaction?.commandScope == .project {
                store.updateInteraction { $0.applyProgrammeEffects(value) }
            } else {
                var project = store.project
                project.applyProgrammeEffects(value)
                do { try store.replaceProject(with: project, actionName: action) }
                catch { onError(error.localizedDescription) }
            }
        })
    }
    return Binding(get: { binding.wrappedValue }, set: { value in
        var copy = value
        if copy.effectScope == nil { copy.effectScope = binding.wrappedValue.editingScope }
        binding.wrappedValue = copy
    })
}

extension ScreenEffectClip {
    /// Preserve inherited components when the inspector touches a single field.
    func applying(_ value: RecordingLens, over base: RecordingLens) -> RecordingLens {
        let changed = value.editedComponents(from: base).intersection(.appearance)
        guard !changed.isEmpty else { return lens }
        let fields = components.union(changed)
        var delta = value
        delta.overrides = fields
        var local = delta.resolved(over: RecordingLens())
        local.overrides = fields
        return local
    }
}
