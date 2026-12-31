import Foundation
import Observation
import RecorderCore

/// A lock follows a row in this editing session. Hiding the row does not
/// remove its protection or affect the mix. It never travels with the movie.
enum TimelineTrackLock: Hashable, Sendable {
    case primary, zoom, screenMotion, cameraMotion
    case subtitles, screenEffects, effects, titles(Int), layer(Int), audio(Int)

    init?(_ lane: TimelineLane) {
        switch lane {
        case .subtitles: self = .subtitles
        case .screenEffects: self = .screenEffects
        case .effects: self = .effects
        case .layer(let index): self = .layer(index)
        case .titles(let index): self = .titles(index)
        case .audio(let index): self = .audio(index)
        case .groupHeader, .moreLayers: return nil
        }
    }

    var title: String {
        switch self {
        case .primary: appLocalized("主轨道")
        case .zoom: appLocalized("缩放")
        case .screenMotion: appLocalized("3D 运镜")
        case .cameraMotion: appLocalized("摄像运动")
        case .subtitles: appLocalized("字幕")
        case .screenEffects: appLocalized("画面效果")
        case .effects: appLocalized("柔化与突出")
        case .layer: appLocalized("画面叠加")
        case .titles: appLocalized("标题")
        case .audio: appLocalized("音频")
        }
    }

    /// Check the actual effect of a command. A ripple cut may also move
    /// captions, and a move may touch two different image or sound rows.
    func changes(from before: RecorderProject, to after: RecorderProject) -> Bool {
        let a = before.timeline, b = after.timeline
        switch self {
        case .primary:
            if a.sourceSequence != b.sourceSequence ||
                a.primarySegmentAudioOverrides != b.primarySegmentAudioOverrides ||
                before.canvas.crop != after.canvas.crop { return true }
            // Adding an unused source to the bin or changing its name is fine.
            if before.additionalSources != after.additionalSources {
                return before.additionalSources.contains { old in
                    after.source(old.id).map { $0.crop != old.crop } ?? false
                }
            }
            return false
        case .zoom: return a.zoomClips != b.zoomClips
        case .screenMotion: return a.screenMotionClips != b.screenMotionClips
        case .cameraMotion: return a.cameraMotionClips != b.cameraMotionClips
        case .subtitles: return a.subtitleCues != b.subtitleCues || a.subtitleStyle != b.subtitleStyle
        case .screenEffects: return a.screenEffectClips != b.screenEffectClips
        case .effects: return a.mosaicClips != b.mosaicClips
        case .titles(let layer):
            return changed(a.stickerClips, b.stickerClips) { $0.layerIndex == layer && $0.titleCard != nil }
                || changed(a.animationClips, b.animationClips) { $0.layerIndex == layer && $0.titleSceneID != nil }
        case .layer(let layer):
            return changed(a.stickerClips, b.stickerClips) { $0.layerIndex == layer && $0.titleCard == nil }
                || changed(a.videoClips, b.videoClips) { $0.layerIndex == layer }
                || changed(a.animationClips, b.animationClips) { $0.layerIndex == layer && $0.titleSceneID == nil }
        case .audio(let lane):
            return changed(a.audioClips, b.audioClips) { $0.lane == lane }
        }
    }

    private func changed<C: Equatable>(_ a: [C], _ b: [C], including: @escaping (C) -> Bool) -> Bool {
        // Equal arrays normally share storage. Scan only a collection that
        // actually changed, without building per-row arrays on live drags.
        a != b && !a.lazy.filter(including).elementsEqual(b.lazy.filter(including))
    }

    var explanation: String {
        String(format: appLocalized("“%@”已锁定。点轨道名称旁的锁，或在轨道菜单中全部解锁。"), title)
    }
}

struct LockedTimelineEdit: LocalizedError {
    let track: TimelineTrackLock
    var errorDescription: String? { track.explanation }
}

@MainActor @Observable
final class TimelineTrackLocks {
    // Stable order lets a multi-row conflict identify the same row on retry.
    private(set) var tracks: [TimelineTrackLock] = []
    @ObservationIgnored private var warnedDraft: UUID?
    @ObservationIgnored var showNotice: ((String) -> Void)?

    func toggle(_ track: TimelineTrackLock) {
        if let index = tracks.firstIndex(of: track) { tracks.remove(at: index) }
        else { tracks.append(track) }
    }

    func unlockAll() { tracks.removeAll() }

    func firstConflict(from original: RecorderProject, to edited: RecorderProject) -> TimelineTrackLock? {
        tracks.first { $0.changes(from: original, to: edited) }
    }

    func allowsPreview(_ id: UUID, from base: RecorderProject, to edited: RecorderProject) -> Bool {
        guard let track = firstConflict(from: base, to: edited) else { return true }
        if warnedDraft != id {
            warnedDraft = id
            showNotice?(track.explanation)
        }
        return false
    }
}
