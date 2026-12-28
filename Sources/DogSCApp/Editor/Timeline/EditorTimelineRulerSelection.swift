import RecorderCore
import SwiftUI

struct TimelineSelectionBand: Equatable {
    let start: Double
    let end: Double
    let hue: EditorTimelineHue
}

extension EditorTimelineView {
    /// Single pass over the selected families. Gaps in a disjoint selection
    /// stay visible, and the artwork follows the live draft during a trim.
    func rulerSelection(for targets: Set<EditorSelection>? = nil) -> [TimelineSelectionBand] {
        // While a single edge or free clip is held, its live band is drawn
        // by the pointer surface without relaying every tick to the ruler.
        if targets == nil, gestureOwnership.primaryEdgeID != nil || overlayUsesSurface || liftedEffectID != nil { return [] }
        if targets == nil, let clip = selectedKeyboardClip {
            let range = gestureOwnership.keyboardTrim ?? clip.startTime...clip.endTime
            return [.init(start: range.lowerBound, end: range.upperBound, hue: .primary)]
        }
        let selected = targets ?? itemsForExtendingSelection
        var primary = targets == nil ? selectedPrimarySegmentIDs : []
        if let targets {
            for case .primarySegment(let id) in targets { primary.insert(id) }
        } else if let id = selectedPrimarySegmentID { primary.insert(id) }
        var bands: [TimelineSelectionBand] = []
        if !primary.isEmpty {
            for clip in primaryDisplaySegments where primary.contains(clip.id) {
                bands.append(.init(start: clip.outputStart, end: clip.outputEnd, hue: .primary))
            }
        }
        guard !selected.isEmpty else { return bands }
        let timeline = displayedEffectTimeline
        func append(_ time: OverlayTiming, _ hue: EditorTimelineHue) {
            bands.append(.init(start: time.startTime, end: time.endTime, hue: hue))
        }
        for clip in timeline.subtitleCues where selected.contains(.subtitle(clip.id)) { append(clip.timing, .subtitle) }
        for clip in timeline.animationClips where selected.contains(.animation(clip.id)) { append(clip.timing, .animation) }
        for clip in timeline.stickerClips where selected.contains(.sticker(clip.id)) { append(clip.timing, .picture) }
        for clip in timeline.videoClips where selected.contains(.videoClip(clip.id)) { append(clip.timing, .overlay) }
        for clip in timeline.screenEffectClips where selected.contains(.screenEffect(clip.id)) { append(clip.timing, .region) }
        for clip in timeline.mosaicClips where selected.contains(.mosaic(clip.id)) { append(clip.timing, .region) }
        for clip in timeline.audioClips where selected.contains(.audioClip(clip.id)) {
            append(clip.timing, clip.kind == .effect ? .soundEffect : .audio)
        }
        for clip in timeline.zoomClips where selected.contains(.zoom(clip.id)) {
            bands.append(.init(start: clip.startTime, end: clip.endTime, hue: .zoom))
        }
        for clip in timeline.screenMotionClips where selected.contains(.screenMotion(clip.id)) {
            bands.append(.init(start: clip.timing.startTime, end: clip.timing.endTime, hue: .motion3D))
        }
        for clip in timeline.cameraMotionClips where selected.contains(.cameraMotion(clip.id)) {
            bands.append(.init(start: clip.timing.startTime, end: clip.timing.endTime, hue: .cameraMotion))
        }
        return bands
    }
}

struct TimelineRulerSelection: View {
    let bands: [TimelineSelectionBand]
    let viewport: ClosedRange<CGFloat>
    let pointsPerSecond: CGFloat

    var body: some View {
        if !bands.isEmpty {
            Canvas { context, size in
                for band in bands {
                    let left = max(0, band.start * pointsPerSecond - viewport.lowerBound)
                    let right = min(size.width, band.end * pointsPerSecond - viewport.lowerBound)
                    guard right > left else { continue }
                    let edge = CGRect(x: left, y: size.height - 2.5, width: max(2, right - left), height: 2.5)
                    context.fill(Path(roundedRect: edge, cornerRadius: 1.25), with: .color(EditorTheme.focus))
                }
            }
            .frame(width: max(1, viewport.upperBound - viewport.lowerBound))
            .offset(x: viewport.lowerBound)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}
