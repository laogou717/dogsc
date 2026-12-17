import RecorderCore
import SwiftUI

/// A miniature, symbolic profile. The full compositor may continue the
/// exit beyond the authored clip. Its mark stays inside the editable bounds.
struct TimelineZoomProfile: Equatable {
    let rise: CGFloat
    let returns: Bool

    init(_ clip: ZoomAnimationClip) {
        rise = clip.paceMode == .slowPush ? 1 : min(clip.enterDuration / max(clip.duration, 0.001), 1)
        returns = clip.exitDuration > 0
    }
}

private struct TimelineZoomLine: Shape {
    let profile: TimelineZoomProfile
    let closed: Bool

    func path(in rect: CGRect) -> Path {
        let low = rect.height * 0.82, high = rect.height * 0.46
        let end = rect.width, exit = profile.returns ? min(end * 0.14, 18) : 0
        let rise = min((end - exit) * profile.rise, end - exit)
        var path = Path()
        path.move(to: CGPoint(x: 0, y: low))
        path.addCurve(to: CGPoint(x: rise, y: high), control1: CGPoint(x: rise * 0.48, y: low),
                      control2: CGPoint(x: rise * 0.4, y: high))
        path.addLine(to: CGPoint(x: end - exit, y: high))
        if exit > 0 {
            path.addCurve(to: CGPoint(x: end, y: low), control1: CGPoint(x: end - exit * 0.4, y: high),
                          control2: CGPoint(x: end - exit * 0.55, y: low))
        }
        if closed {
            path.addLine(to: CGPoint(x: end, y: rect.height))
            path.addLine(to: CGPoint(x: 0, y: rect.height))
            path.closeSubpath()
        }
        return path
    }
}

struct TimelineZoomMark: View {
    let profile: TimelineZoomProfile
    let label: String
    let width: CGFloat
    let leading: CGFloat
    let emphasis: EditorTimelineClipEmphasis

    var body: some View {
        let hue = EditorTimelineHue.zoom
        ZStack(alignment: .leading) {
            TimelineZoomLine(profile: profile, closed: true).fill(hue.solid.opacity(0.10))
            TimelineZoomLine(profile: profile, closed: false).stroke(hue.solid.opacity(0.42), lineWidth: 1.25)
            if width > 42 {
                HStack(spacing: 4) {
                    if width > 82 { TimelineGlyph(kind: .zoom, size: 12) }
                    Text(label).lineLimit(1)
                }
                .font(.appUI(size: 11.5, weight: .semibold))
                .foregroundStyle(hue.clipInk)
                .padding(.horizontal, 4)
                .background(hue.clipFill(emphasis), in: RoundedRectangle(cornerRadius: 4))
                .padding(.horizontal, emphasis == .idle ? 5 : 8)
                .frame(maxWidth: width, alignment: .leading)
                .offset(x: leading)
            }
        }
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
        HStack(spacing: 0) {
            diamond
            Rectangle().fill(hue.solid.opacity(0.42)).frame(height: 1)
            diamond
        }
        .padding(.horizontal, width < 24 ? 2 : emphasis == .idle ? 6 : 10)
        .overlay(alignment: .leading) {
            if visible > 68 {
                HStack(spacing: 4) {
                    if visible > 96 { TimelineGlyph(kind: hue.glyph, size: 12) }
                    Text(label).font(.appUI(size: 11.5, weight: .medium)).lineLimit(1)
                }
                .foregroundStyle(hue.clipInk)
                .padding(.horizontal, 5)
                .background(hue.clipFill(emphasis), in: RoundedRectangle(cornerRadius: 4))
                .frame(maxWidth: visible - 30, alignment: .leading)
                .offset(x: max(labelWindow?.lowerBound ?? 0, emphasis == .idle ? 12 : 16))
            }
        }
        .allowsHitTesting(false)
    }

    private var diamond: some View {
        Rectangle().fill(hue.solid.opacity(0.64))
            .frame(width: width > 25 ? 5 : 2.5, height: width > 25 ? 5 : 2.5)
            .rotationEffect(.degrees(45))
    }
}

extension EditorTimelineView {
    /// A short clip can put its visible trim handle over an adjacent clip.
    /// Keep the body hit for a click, but use the displayed handle on drag.
    func effectDragTarget(hit: ZoomTrackHitZone, grip: ZoomTrackHitZone?,
                          selection: (UUID) -> EditorSelection) -> ZoomTrackHitZone {
        guard let grip, !NSEvent.modifierFlags.contains(.option) else { return hit }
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
