import SwiftUI

/// Only surface a command over an actionable seam. Restoring a source
/// interval changes the duration of the work. Joining a split never does.
enum TimelineCutAction: Equatable {
    case leading(EditorTimelineLeadingGap)
    case between(EditorTimelineSegmentJunction)
    case trailing(EditorTimelineTrailingGap)

    var time: TimeInterval {
        switch self {
        case .leading: 0
        case .between(let junction): junction.outputTime
        case .trailing(let gap): gap.outputTime
        }
    }

    var joins: Bool {
        if case .between(let junction) = self { return !junction.hasRemovedSourceGap }
        return false
    }

    var label: String {
        switch self {
        case .leading(let gap): return String(format: appLocalized("恢复开头 %@ 秒"), seconds(gap.removedDuration))
        case .trailing(let gap): return String(format: appLocalized("恢复结尾 %@ 秒"), seconds(gap.removedDuration))
        case .between(let junction):
            if joins { return appLocalized("合并切口") }
            return String(format: appLocalized("恢复 %@ 秒"), seconds(junction.removedDuration))
        }
    }

    private func seconds(_ duration: TimeInterval) -> String {
        if duration < 0.001 { return "<0.001" }
        return duration.formatted(.number.precision(.fractionLength(0...3)))
    }

    static func nearest(at x: CGFloat, width: CGFloat, duration: TimeInterval,
                        leading: EditorTimelineLeadingGap?, junctions: [EditorTimelineSegmentJunction],
                        trailing: EditorTimelineTrailingGap?) -> Self? {
        guard width > 0, duration > 0 else { return nil }
        let distance = duration / width
        let indices = EditorTimelineViewportPresentation.visiblePointIndices(
            in: junctions, timeRange: (x - 5) * distance...(x + 5) * distance, time: \.outputTime)
        var best: Self?
        var closest: CGFloat = 5.01
        func inspect(_ action: Self) {
            let gap = abs(action.time / distance - x)
            if gap < closest {
                best = action
                closest = gap
            }
        }
        if let leading { inspect(.leading(leading)) }
        if let trailing { inspect(.trailing(trailing)) }
        for index in indices { inspect(.between(junctions[index])) }
        return best
    }
}

extension EditorTimelineView {
    private var allowsCutTip: Bool {
        timelineTool == .select && !isOptionHeld && gestureOwnership.activeIntent == nil
            && !editorStore.trackLocks.tracks.contains(.primary)
    }

    private func isCurrent(_ action: TimelineCutAction) -> Bool {
        switch action {
        case .leading(let gap): primaryLeadingGap == gap
        case .trailing(let gap): primaryTrailingGap == gap
        case .between(let junction): primarySegmentJunctions.contains(junction)
        }
    }

    @ViewBuilder
    func primaryCutTip(width: CGFloat, duration: TimeInterval) -> some View {
        if let cut = hoveredCut, allowsCutTip, isCurrent(cut) {
            let rect = cutTipFrame(cut, width: width, duration: duration)
            Button {
                hoveredCut = nil
                guard allowsCutTip, isCurrent(cut) else { return }
                switch cut {
                case .leading: restorePrimaryLeadingGap()
                case .trailing(let gap): restorePrimaryTrailingGap(gap)
                case .between(let junction):
                    if cut.joins { mergePrimarySegments(at: junction) }
                    else { restorePrimaryGap(junction) }
                }
            } label: {
                HStack(spacing: 5) {
                    AppLineIcon(kind: cut.joins ? .link : .undo, size: 14)
                        .foregroundStyle(EditorTheme.accent)
                    Text(cut.label).font(.appUI(size: 12, weight: .medium))
                        .foregroundStyle(EditorTheme.primaryText)
                        .lineLimit(1).minimumScaleFactor(0.85)
                }
                .frame(width: rect.width, height: rect.height)
                .background(EditorTheme.panelRaised, in: Capsule())
                .overlay(Capsule().strokeBorder(EditorTheme.hairline, lineWidth: 0.7))
                .shadow(color: .black.opacity(0.13), radius: 3, y: 1)
                .contentShape(Capsule())
            }
            .buttonStyle(.editorInlineAction)
            .accessibilityLabel(cut.label)
            .accessibilityIdentifier("editor.timeline.cutTip")
            .offset(x: rect.minX - (timelineScrollView?.timelineVisibleMediaRect.minX ?? 0), y: rect.minY)
            .transition(.opacity)
        }
    }

    private func cutTipFrame(_ cut: TimelineCutAction, width: CGFloat, duration: TimeInterval) -> CGRect {
        let visible = clampedTimelineVisibleDocumentRange(width: width)
        let widthNeeded = ceil(AppTypography.regularTextWidth(cut.label, size: 12)) + 43
        let tipWidth = min(widthNeeded, max(visible.upperBound - visible.lowerBound, 1))
        let center = CGFloat(cut.time / max(duration, 0.001)) * width
        let x = min(max(center - tipWidth / 2, visible.lowerBound), visible.upperBound - tipWidth)
        return CGRect(x: x, y: primaryLaneTop + EditorTimelineClipGeometry.pictureInset - 30, width: tipWidth, height: 24)
    }

    func updatePrimarySeamHover(at viewportPoint: CGPoint?) {
        guard let viewportPoint, allowsCutTip else {
            if hoveredCut != nil { hoveredCut = nil }
            return
        }
        let point = CGPoint(x: viewportPoint.x + (timelineScrollView?.timelineVisibleMediaRect.minX ?? 0),
                            y: viewportPoint.y)
        let width = primaryInteractionWidth, duration = max(timelineDuration, 0.001)
        let top = primaryLaneTop + EditorTimelineClipGeometry.pictureInset
        let next = (top...(top + primaryVideoHeight)).contains(point.y) ? TimelineCutAction.nearest(
            at: point.x, width: width, duration: duration, leading: primaryLeadingGap,
            junctions: primarySegmentJunctions, trailing: primaryTrailingGap
        ) : nil
        if let current = hoveredCut, next == nil, point.y <= top + 22, isCurrent(current) {
            // A user moves diagonally from a trim edge towards the hint.
            // Keep it while crossing the last few points of the track, but
            // allow a neighbouring cut under the cursor to take precedence.
            let tip = cutTipFrame(current, width: width, duration: duration)
            let bridge = CGRect(x: tip.minX - 5, y: tip.minY, width: tip.width + 10, height: top + 22 - tip.minY)
            if bridge.contains(point) { return }
        }
        if hoveredCut != next { hoveredCut = next }
    }
}
