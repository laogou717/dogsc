import Combine
import Foundation
import RecorderCore

/// Lightweight per-domain notification channel so visual slider drags never
/// invalidate the timeline or audio mix, and audio fader drags never rebuild
/// the Metal canvas or timeline.
@MainActor
final class EditorPreviewChannel: ObservableObject {
    @Published private(set) var generation: UInt64 = 0

    func bump() {
        generation &+= 1
    }
}

struct EditorPreviewDomains: OptionSet {
    let rawValue: UInt8
    static let visual = Self(rawValue: 1 << 0)
    static let timeline = Self(rawValue: 1 << 1)
    static let audio = Self(rawValue: 1 << 2)
    static let inspector = Self(rawValue: 1 << 3)
    static let all: Self = [.visual, .timeline, .audio, .inspector]
}

/// Continuous edits notify only the affected preview domains (monitor, timeline,
/// audio mix, inspector). The document, media bin and chat keep their committed
/// snapshot until release.
@MainActor
final class EditorTimelineInteractionState: ObservableObject {
    let locks = TimelineTrackLocks()
    @Published private(set) var generation: UInt64 = 0
    let visualChannel = EditorPreviewChannel()
    let timelineChannel = EditorPreviewChannel()
    let audioChannel = EditorPreviewChannel()
    private var interactionID: UUID?
    private var project: RecorderProject?
    private var touchedDomains: EditorPreviewDomains = []

    func project(for id: UUID?) -> RecorderProject? {
        guard let id, id == interactionID else { return nil }
        return project
    }

    @discardableResult
    func update(
        id: UUID,
        base: RecorderProject,
        domains: EditorPreviewDomains = .all,
        _ mutation: (inout RecorderProject) -> Void
    ) -> Bool {
        var next = project(for: id) ?? base
        mutation(&next)
        guard locks.allowsPreview(id, from: base, to: next) else { return false }
        interactionID = id
        project = next
        touchedDomains.formUnion(domains)
        if domains.contains(.inspector) { generation &+= 1 }
        if domains.contains(.visual) { visualChannel.bump() }
        if domains.contains(.timeline) { timelineChannel.bump() }
        if domains.contains(.audio) { audioChannel.bump() }
        return true
    }

    func clear() {
        guard interactionID != nil else { return }
        let domains = touchedDomains
        interactionID = nil
        project = nil
        touchedDomains = []
        if domains.contains(.inspector) || domains.isEmpty { generation &+= 1 }
        if domains.contains(.visual) || domains.isEmpty { visualChannel.bump() }
        if domains.contains(.timeline) { timelineChannel.bump() }
        if domains.contains(.audio) { audioChannel.bump() }
    }
}
