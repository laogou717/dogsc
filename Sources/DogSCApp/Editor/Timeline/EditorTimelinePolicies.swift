import Foundation
import RecorderCore

enum EditorTimelineZoomPolicy {
    static let minimum = 1.0
    static let maximum = 4_096.0

    static func clamped(_ value: Double) -> Double {
        min(max(value.isFinite ? value : minimum, minimum), maximum)
    }
}

enum EditorTimelineSelectionPresentation {
    static func primarySegmentID(from selection: EditorSelection?) -> UUID? {
        guard case let .primarySegment(id) = selection else { return nil }
        return id
    }

    static func primarySegmentIDs(in sourceSequence: SourceSequence) -> [UUID] {
        switch sourceSequence {
        case .fullRecording:
            return [TimelineMap.fullRecordingSegmentID]
        case let .edited(segments):
            return segments.map(\.id)
        }
    }

    static func reconcilingSelection(
        _ selection: EditorSelection?,
        in timeline: ProjectTimeline
    ) -> EditorSelection? {
        switch selection {
        case let .primarySegment(id):
            return primarySegmentIDs(in: timeline.sourceSequence).contains(id) ? selection : .canvas
        case let .screenMotion(id):
            return timeline.screenMotionClips.contains { $0.id == id } ? selection : .screenMotionTrack
        case let .cameraMotion(id):
            return timeline.cameraMotionClips.contains { $0.id == id } ? selection : .camera
        case let .zoom(id):
            return timeline.zoomClips.contains { $0.id == id } ? selection : .zoomTrack
        case let .screenEffect(id):
            return timeline.screenEffectClips.contains { $0.id == id } ? selection : .canvas
        case let .mosaic(id):
            return timeline.mosaicClips.contains { $0.id == id } ? selection : .canvas
        case let .sticker(id):
            return timeline.stickerClips.contains { $0.id == id } ? selection : .canvas
        case let .animation(id):
            return timeline.animationClips.contains { $0.id == id } ? selection : .canvas
        case let .audioClip(id):
            return timeline.audioClips.contains { $0.id == id } ? selection : .canvas
        case let .subtitle(id):
            return timeline.subtitleCues.contains { $0.id == id } ? selection : .canvas
        case let .videoClip(id):
            return timeline.videoClips.contains { $0.id == id } ? selection : .canvas
        default:
            return selection
        }
    }
}

enum EditorTimelineDeleteTarget: Equatable {
    case primarySegment(UUID)
    case screenMotion(UUID)
    case cameraMotion(UUID)
    case zoom(UUID)
    case screenEffect(UUID)
    case mosaic(UUID)
    case sticker(UUID)
    case animation(UUID)
    case audioClip(UUID)
    case subtitle(UUID)
    case videoClip(UUID)

    init?(selection: EditorSelection?) {
        switch selection {
        case let .primarySegment(id): self = .primarySegment(id)
        case let .screenMotion(id): self = .screenMotion(id)
        case let .cameraMotion(id): self = .cameraMotion(id)
        case let .zoom(id): self = .zoom(id)
        case let .screenEffect(id): self = .screenEffect(id)
        case let .mosaic(id): self = .mosaic(id)
        case let .sticker(id): self = .sticker(id)
        case let .animation(id): self = .animation(id)
        case let .audioClip(id): self = .audioClip(id)
        case let .subtitle(id): self = .subtitle(id)
        case let .videoClip(id): self = .videoClip(id)
        case nil, .canvas, .screen, .keyboard, .crop, .zoomTrack, .screenMotionTrack, .cursor, .camera, .audio:
            return nil
        }
    }
}
