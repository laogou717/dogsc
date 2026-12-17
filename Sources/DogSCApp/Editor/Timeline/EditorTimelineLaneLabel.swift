import SwiftUI

/// All track headers share the same three columns, including empty action
/// slots. Different title lengths never move icons, actions or row boundaries.
struct EditorTimelineLaneLabel: View {
    let title: String
    let symbol: TimelineGlyph.Kind
    var tint: Color = EditorTheme.chrome(0.48)
    var onHide: (() -> Void)?
    var horizontalInset: CGFloat = EditorTimelineLabelMetrics.inset
    /// Icon-only column: the name moves into the tooltip.
    var collapsed = false
    /// Clips on the lane, shown quietly at the end (mockup `.ct`).
    var count: Int? = nil
    /// The main track reads as the primary row.
    var emphasized = false
    var fold: (() -> Void)?
    var folded = false
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: EditorTimelineLabelMetrics.spacing) {
            TimelineGlyph(kind: symbol, size: EditorTimelineLabelMetrics.icon)
                .foregroundStyle(tint)
                .frame(width: EditorTimelineLabelMetrics.icon, height: EditorTimelineLabelMetrics.icon)
                .accessibilityHidden(true)
            if !collapsed {
                Text(appLocalized(title))
                    .font(.appUI(size: 12, weight: emphasized ? .semibold : .medium))
                    .foregroundStyle(emphasized || isHovered ? EditorTheme.primaryText : EditorTheme.secondaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.86)
                    .allowsTightening(true)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity.combined(with: .offset(x: -6)))
                if let count, count > 0 {
                    EditorTimelineLabelCount(count: count)
                        .opacity(isHovered && onHide != nil ? 0 : 1)
                }
            }
        }
        .padding(.leading, collapsed ? EditorTimelineLabelMetrics.collapsedInset : horizontalInset)
        .padding(.trailing, collapsed ? 0 : 9)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .clipped()
        .overlay(alignment: .leading) {
            if let fold {
                Button(action: fold) {
                    TimelineGlyph(kind: .down, size: 10)
                        .rotationEffect(.degrees(folded ? -90 : 0))
                        .foregroundStyle(isHovered ? EditorTheme.primaryText : EditorTheme.tertiaryText)
                        .padding(.leading, 4)
                        .frame(width: folded ? nil : (collapsed ? 52 : horizontalInset),
                               height: 24, alignment: .leading)
                        .frame(maxWidth: folded ? .infinity : nil, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(appLocalized(folded ? "展开这一组" : "折叠这一组"))
                .accessibilityLabel(appLocalized(folded ? "展开这一组" : "折叠这一组"))
            }
        }
        // The hide action takes the count's place only under the pointer,
        // so it never takes width from the name.
        .overlay(alignment: .trailing) {
            if let onHide, !collapsed {
                Button(action: onHide) {
                    TimelineGlyph(kind: .eyeOff, size: 13)
                        .foregroundStyle(EditorTheme.tertiaryText)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: EditorInterfaceRadius.control))
                .opacity(isHovered ? 1 : 0)
                .padding(.trailing, 7)
                .help(String(format: appLocalized("隐藏“%@”轨道；效果仍然生效"), appLocalized(title)))
                .accessibilityLabel(String(format: appLocalized("隐藏“%@”轨道"), appLocalized(title)))
            }
        }
        .help(collapsed ? appLocalized(title) : "")
        .onHover { isHovered = $0 }
    }
}

/// One geometry for every row in the label column, so icons, chevrons,
/// names and counts sit on the same verticals whatever the row kind.
enum EditorTimelineLabelMetrics {
    static let inset: CGFloat = 18
    static let icon: CGFloat = 15
    static let spacing: CGFloat = 8
    /// Where names start: sub-rows (layer numbers) indent to this column.
    static var nameColumn: CGFloat { inset + icon + spacing }
    /// Centres a 15 pt glyph in the 52 pt icon-only column.
    static let collapsedInset: CGFloat = 18.5
}

/// The quiet count at the end of a label row.
struct EditorTimelineLabelCount: View {
    let count: Int

    var body: some View {
        Text("\(count)")
            .font(.appUI(size: 11, design: .monospaced))
            .foregroundStyle(EditorTheme.tertiaryText)
            .lineLimit(1)
            .fixedSize()
            .contentTransition(.numericText())
    }
}

extension EditorTimelineView {
    func timelineRowGrid(labelWidth: CGFloat) -> some View {
        // Draw fine row guides in the viewport rather than building a
        // document-sized bitmap when zoomed into a long recording.
        var guides: [CGFloat] = []
        var top = timelineRulerHeight
        func append(_ height: CGFloat) {
            guides.append(top + height / 2)
            top += height
        }
        func post(_ lanes: [TimelineLane]) {
            for lane in lanes {
                let count = lane.holdsClips ? max(1, laneRows(lane).count) : 1
                let pitch = rowPitch(for: lane)
                for _ in 0..<count { append(pitch) }
            }
        }
        post(upperLanes)
        top += primaryTimelineHeight
        if showsCameraSyncTimeline { append(cameraSyncTimelineHeight) }
        if showsZoomTimeline || motionGroupFolded { append(zoomTimelineHeight) }
        if showsScreenMotionTimeline { append(motionTimelineHeight) }
        if showsCameraMotionTimeline { append(motionTimelineHeight) }
        post(lowerLanes)
        return Canvas { context, size in
            context.fill(
                Path(CGRect(x: 0, y: 0, width: labelWidth, height: size.height)),
                with: .color(EditorTheme.chromeBar)
            )
            var lines = Path()
            for y in guides {
                lines.move(to: CGPoint(x: labelWidth, y: y))
                lines.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(lines, with: .color(EditorTheme.chrome(0.055)), lineWidth: 0.5)
            var labelDivider = Path()
            labelDivider.move(to: CGPoint(x: labelWidth - 0.5, y: 0))
            labelDivider.addLine(to: CGPoint(x: labelWidth - 0.5, y: size.height))
            context.stroke(labelDivider, with: .color(EditorTheme.chrome(0.07)), lineWidth: 0.5)
        }
        .allowsHitTesting(false)
    }
}

/// SwiftUI frames, Canvas and native playhead layers must all see the same
/// interpolated width. Animating only a frame leaves the latter two at the
/// final position immediately, because time-bound geometry rejects implicit
/// animation. Keep that protection and interpolate its input instead.
struct EditorTimelineColumnLayout<Content: View>: View, Animatable {
    nonisolated var labelWidth: CGFloat
    @ViewBuilder var content: (CGFloat) -> Content

    nonisolated var animatableData: CGFloat {
        get { labelWidth }
        set { labelWidth = newValue }
    }

    var body: some View { content(labelWidth) }
}

extension AnyTransition {
    static var timelineLane: AnyTransition {
        guard !RecorderMotion.reduces else { return .opacity }
        return .asymmetric(
            insertion: .opacity.animation(.easeOut(duration: 0.16)),
            removal: .opacity.animation(.easeIn(duration: 0.1))
        )
    }
}

extension View {
    /// The hairline under a timeline row (a lane or its header).
    func timelineRowDivider(strong: Bool = false) -> some View {
        overlay(alignment: .bottom) {
            Rectangle()
                .fill(EditorTheme.chrome(strong ? 0.085 : 0.055))
                .frame(height: 0.5)
                .allowsHitTesting(false)
        }
    }
}
