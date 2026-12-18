import RecorderCore
import SwiftUI

/// A miniature, symbolic profile. The full compositor may continue the
/// exit beyond the authored clip. Its mark stays inside the editable bounds.
struct TimelineZoomProfile: Equatable {
    let rise: CGFloat
    let returns: Bool
    let pullsBack: Bool

    init(_ clip: ZoomAnimationClip) {
        pullsBack = clip.paceMode == .pullBack
        rise = clip.paceMode == .slowPush ? 1 : min(clip.enterDuration / max(clip.duration, 0.001), 1)
        returns = clip.exitDuration > 0
    }
}

/// Keep the focus, amount and easing legible as one quiet line. An
/// extremely narrow clip shows just its motion; a long clip keeps the
/// information near its visible leading edge instead of under the label.
struct TimelineZoomDiagram {
    let width: CGFloat
    let extended: Bool
    let selected: Bool

    var showLabel: Bool { width > 42 }
    var showIcon: Bool { width > 68 }
    var inset: CGFloat { selected ? 11 : (showIcon ? 9 : 5) }
    var labelWidth: CGFloat { max(0, min(width - 2 * inset, (extended ? 121 : 57))) }

    func path(in box: CGRect, profile: TimelineZoomProfile) -> CGPath {
        let path = CGMutablePath()
        let begin: CGFloat = showLabel ? inset + labelWidth + 8 : min(5, width * 0.18)
        let span = min(width - begin - (showLabel ? 12 : begin), 316)
        guard span >= (showLabel ? 24 : 5) else { return path }
        let start = box.minX + begin
        let low = box.minY + box.height * 0.69
        let high = box.minY + box.height * 0.31
        let end = start + span
        if profile.pullsBack {
            path.move(to: .init(x: start, y: high))
            path.addCurve(to: .init(x: end, y: low),
                          control1: .init(x: start + span * 0.4, y: high),
                          control2: .init(x: end - span * 0.4, y: low))
            return path
        }
        let exit = profile.returns ? min(23, span * 0.32) : 0
        let ramp = min(span - exit, max(min(span * 0.28, 16), (span - exit) * profile.rise))
        path.move(to: .init(x: start, y: low))
        path.addCurve(to: .init(x: start + ramp, y: high),
                      control1: .init(x: start + ramp * 0.60, y: low),
                      control2: .init(x: start + ramp * 0.40, y: high))
        path.addLine(to: .init(x: end - exit, y: high))
        if exit > 0 {
            path.addCurve(to: .init(x: end, y: low),
                          control1: .init(x: end - exit * 0.40, y: high),
                          control2: .init(x: end - exit * 0.60, y: low))
        }
        return path
    }
}

struct TimelineZoomMark: View {
    let profile: TimelineZoomProfile
    let label: String
    let extended: Bool
    let width: CGFloat
    let leading: CGFloat
    let emphasis: EditorTimelineClipEmphasis

    var body: some View {
        let diagram = TimelineZoomDiagram(width: width, extended: extended,
                                          selected: emphasis == .selected || emphasis == .editing)
        ZStack(alignment: .leading) {
            Canvas { context, size in
                let path = diagram.path(in: CGRect(origin: .zero, size: size), profile: profile)
                context.stroke(Path(path), with: .color(emphasis.detail.opacity(emphasis.active ? 0.88 : 0.62)),
                               style: .init(lineWidth: 1.25, lineCap: .round, lineJoin: .round))
            }
            if diagram.showLabel {
                HStack(spacing: 4) {
                    if diagram.showIcon { TimelineGlyph(kind: .zoom, size: 12) }
                    Text(label).lineLimit(1)
                }
                .font(.appUI(size: 11.5, weight: .semibold))
                .foregroundStyle(emphasis.label)
                .frame(maxWidth: diagram.labelWidth, alignment: .leading)
                .padding(.leading, diagram.inset)
            }
        }
        .frame(width: min(width, 470), alignment: .leading)
        .offset(x: leading)
        .allowsHitTesting(false)
    }
}

struct TimelineMotionMark: View {
    let hue: EditorTimelineHue
    let label: String
    let width: CGFloat
    let labelWindow: ClosedRange<CGFloat>?
    let emphasis: EditorTimelineClipEmphasis

    var body: some View {
        let visible = labelWindow.map { $0.upperBound - $0.lowerBound } ?? width
        if hue == .cameraMotion {
            HStack(spacing: 5) {
                if visible >= 28 { TimelineGlyph(kind: .video, size: 13) }
                if visible >= 60 {
                    Text(label).font(.appUI(size: 11.5, weight: .medium)).lineLimit(1)
                }
            }
            .foregroundStyle(emphasis.label)
            .padding(.horizontal, emphasis.active ? 11 : 10)
            .frame(width: visible, alignment: .leading)
            .offset(x: labelWindow?.lowerBound ?? 0)
            .allowsHitTesting(false)
        } else {
            HStack(spacing: 0) {
                diamond
                Rectangle().fill(emphasis.detail.opacity(0.42)).frame(height: 1)
                diamond
            }
            .padding(.horizontal, width < 24 ? 2 : emphasis == .idle ? 6 : 10)
            .overlay(alignment: .leading) {
                if visible > 68 {
                    HStack(spacing: 4) {
                        if visible > 96 { TimelineGlyph(kind: hue.glyph, size: 12) }
                        Text(label).font(.appUI(size: 11.5, weight: .medium)).lineLimit(1)
                    }
                    .foregroundStyle(emphasis.label)
                    .padding(.horizontal, 5)
                    .background {
                        RoundedRectangle(cornerRadius: 4).fill(hue.clipFill(emphasis))
                    }
                    .frame(maxWidth: visible - 30, alignment: .leading)
                    .offset(x: max(labelWindow?.lowerBound ?? 0, emphasis == .idle ? 12 : 16))
                }
            }
            .allowsHitTesting(false)
        }
    }

    private var diamond: some View {
        Rectangle().fill(emphasis.detail.opacity(0.64))
            .frame(width: width > 25 ? 5 : 2.5, height: width > 25 ? 5 : 2.5)
            .rotationEffect(.degrees(45))
    }
}

extension EditorTimelineView {
    /// A short clip can put its visible trim handle over an adjacent clip.
    /// Keep the body hit for a click, but use the displayed handle on drag.
    func effectDragTarget(hit: ZoomTrackHitZone, grip: ZoomTrackHitZone?,
                          selection: (UUID) -> EditorSelection) -> ZoomTrackHitZone {
        guard let grip, !timelinePressModifiers.contains(.option) else { return hit }
        switch hit {
        case .empty: break
        case let .move(id), let .resize(id, _): effectGripClickTarget = selection(id)
        }
        return grip
    }

    func zoomGrip(at p: CGPoint, width: CGFloat, duration: Double) -> ZoomTrackHitZone? {
        guard let id = selectedZoomID, duration > 0 else { return nil }
        let clips = timelineZoomSegments
        guard let index = derivedPresentationCache.zoomSegmentIndex(for: id), clips.indices.contains(index) else { return nil }
        let clip = clips[index]
        let rect = CGRect(x: clip.startTime / duration * width, y: (zoomTimelineHeight - zoomBarHeight) / 2,
                          width: max((clip.endTime - clip.startTime) / duration * width, 14), height: zoomBarHeight)
        guard let leading = TimelineTrimGrip.leadingEdge(at: p, in: rect) else { return nil }
        return .resize(id, leading: leading)
    }

    func motionGrip(at p: CGPoint, track: EditorMotionTimelineTrack, clips: [EditorMotionTimelineClip],
                    width: CGFloat, duration: Double) -> ZoomTrackHitZone? {
        guard let id = track == .screen ? selectedScreenMotionID : selectedCameraMotionID, duration > 0 else { return nil }
        let index = track == .screen ? derivedPresentationCache.screenMotionClipIndex(for: id)
            : derivedPresentationCache.cameraMotionClipIndex(for: id)
        guard let index, clips.indices.contains(index), clips[index].id == id else { return nil }
        let timing = clips[index].timing
        let rect = CGRect(x: timing.startTime / duration * width, y: (motionTimelineHeight - motionClipHeight) / 2,
                          width: max(timing.duration / duration * width, 7), height: motionClipHeight)
        guard let leading = TimelineTrimGrip.leadingEdge(at: p, in: rect) else { return nil }
        return .resize(id, leading: leading)
    }
}
