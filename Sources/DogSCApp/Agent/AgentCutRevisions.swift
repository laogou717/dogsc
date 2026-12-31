import Foundation
import RecorderCore

extension SourceSequence {
    /// Cropping or restyling an occurrence never shifts the recording or
    /// replaces its audio. Keep the identity, media and full source clock.
    var speechSequence: SourceSequence {
        guard case let .edited(segments) = self else { return self }
        return .edited(segments.map {
            var segment = $0
            segment.sceneStyle = nil
            segment.crop = nil
            segment.mediaRotation = nil
            return segment
        })
    }
}

/// Only a revision actually returned by this editor can be compared with a
/// later cut. The saved value is a reference for validation, never for writing.
struct AgentCutRevisions {
    struct Snapshot {
        let project: RecorderProject
        let durations: [UUID: TimeInterval]
    }

    enum Conflict: LocalizedError {
        case unknown, clock, overlap, busy

        var errorDescription: String? {
            switch self {
            case .unknown:
                "Stale or invalid revision. Nothing changed. Read timeline_get again before editing."
            case .clock:
                "The source, audio, timing or frame rate changed since this revision. Nothing changed. Read timeline_get, recheck the affected speech and use current word IDs."
            case .overlap:
                "An edit overlaps the cut or the region it would ripple. Nothing changed. Read timeline_get and review the affected ranges before retrying."
            case .busy:
                "The timeline is being edited. Nothing changed. Wait for the edit to finish, then read timeline_get before retrying."
            }
        }

        var detail: String {
            switch self {
            case .unknown: "需要重新读取时间线"
            case .clock: "主轨或声音已变化，需要重新核对口播"
            case .overlap: "剪切会影响刚修改的片段，已保留你的编辑"
            case .busy: "时间线正在编辑，已暂停本次操作"
            }
        }
    }

    private var recent: [(String, Snapshot)] = []

    mutating func remember(_ revision: String, project: RecorderProject, durations: [UUID: TimeInterval]) {
        recent.removeAll { $0.0 == revision }
        recent.append((revision, Snapshot(project: project, durations: durations)))
        if recent.count > 12 { recent.removeFirst() }
    }

    /// A preview depends on a validated speech snapshot and the output clock.
    /// A write also has to protect everything that will be moved by the ripple.
    func validate(_ revision: Any?, project: RecorderProject, durations: [UUID: TimeInterval],
                  rippleFrom first: TimeInterval?) throws {
        guard let revision else { return }
        guard let token = revision as? String else { throw Conflict.unknown }
        if let reference = recent.last(where: { $0.0 == token })?.1 {
            guard reference.durations == durations else { throw Conflict.clock }
            try Self.validateChanges(from: reference.project, to: project, rippleFrom: first)
        } else if token != (try AgentTimelineAccess.revision(project)) {
            throw Conflict.unknown
        }
    }

    static func validateChanges(from previous: RecorderProject, to current: RecorderProject,
                                rippleFrom first: TimeInterval?) throws {
        guard previous != current else { return }
        let a = previous.timeline, b = current.timeline
        guard a.sourceSequence.speechSequence == b.sourceSequence.speechSequence,
              previous.media == current.media,
              previous.additionalSources.elementsEqual(current.additionalSources, by: {
                  $0.id == $1.id && $0.media == $1.media
              }),
              a.primarySegmentAudioOverrides == b.primarySegmentAudioOverrides,
              previous.audio == current.audio, previous.exportSettings.frameRate == current.exportSettings.frameRate
        else { throw Conflict.clock }
        guard let first else { return }
        // Compare BOTH sides. A move across the boundary, deletion, addition,
        // or a change to a clip straddling the first cut must all be detected.
        func unchanged<T: Equatable>(_ old: [T], _ new: [T], end: (T) -> Double) -> Bool {
            old == new || old.filter { end($0) > first } == new.filter { end($0) > first }
        }
        guard unchanged(a.videoClips, b.videoClips, end: { $0.timing.endTime }),
              unchanged(a.audioClips, b.audioClips, end: { $0.timing.endTime }),
              unchanged(a.animationClips, b.animationClips, end: { $0.timing.endTime }),
              unchanged(a.stickerClips, b.stickerClips, end: { $0.timing.endTime }),
              unchanged(a.mosaicClips, b.mosaicClips, end: { $0.timing.endTime }),
              unchanged(a.zoomClips, b.zoomClips, end: { $0.endTime }),
              unchanged(a.screenMotionClips, b.screenMotionClips, end: { $0.timing.endTime }),
              unchanged(a.cameraMotionClips, b.cameraMotionClips, end: { $0.timing.endTime }),
              unchanged(a.screenEffectClips, b.screenEffectClips, end: { $0.timing.endTime }),
              unchanged(a.subtitleCues, b.subtitleCues, end: { $0.timing.endTime }),
              a.keyboardEdits == b.keyboardEdits
        else { throw Conflict.overlap }
    }
}
