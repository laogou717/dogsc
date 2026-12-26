import Foundation
import RecorderCore

/// Immutable result of the CPU-heavy pointer work performed after all capture
/// tracks have stopped. Keeping this outside AppModel makes it safe to execute
/// on a detached user-initiated task without publishing half-finished editor
/// state through MainActor.
struct RecordingPointerFinalizationResult: Equatable, Sendable {
    let events: [PointerEventRecord]
    let automaticZoomAnimations: [ZoomAnimationClip]

    func applyKeyboardVisibility(to project: inout RecorderProject) {
        // Only newly recorded takes have opted in. Opening an existing
        // project (including one with hidden hints) never changes it.
        let recorded = events.contains { $0.keyboardActivity != nil }
        project.timeline.showsKeyboardHints = recorded ? (project.timeline.showsKeyboardHints ?? true) : nil
    }
}

enum RecordingPointerFinalization {
    nonisolated static func prepare(
        events: [PointerEventRecord],
        startOffset: TimeInterval,
        sourceStartTime: TimeInterval,
        easing: ZoomEasingPreset,
        transitionDuration: TimeInterval
    ) throws -> RecordingPointerFinalizationResult {
        try Task.checkCancellation()
        let lastClickOutside = events.last(where: { $0.kind != .move })?.outsideCaptureClick == true
        let visibleEvents = events.contains(where: { $0.outsideCaptureClick })
            ? events.filter { !$0.outsideCaptureClick } : events
        let aligned = PointerTimelineAlignment.align(
            visibleEvents,
            startOffset: startOffset,
            sourceStartTime: sourceStartTime
        )
        try Task.checkCancellation()
        let animations = AutoZoomPlanner.makeAnimations(
            for: aligned,
            easing: easing,
            transitionDuration: transitionDuration,
            discardLastClick: !lastClickOutside,
            anticipation: 0.50
        )
        try Task.checkCancellation()
        return RecordingPointerFinalizationResult(
            events: aligned,
            automaticZoomAnimations: animations
        )
    }

    nonisolated static func persist(
        _ events: [PointerEventRecord],
        session: RecordingSession
    ) throws {
        try Task.checkCancellation()
        try ProjectStore.savePointerEvents(events, session: session)
        try Task.checkCancellation()
    }
}
