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
    var lock: Binding<Bool>?
    var reservesMenu = false
    var showsFilm: Bool?
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: EditorTimelineLabelMetrics.spacing) {
            let locked = lock?.wrappedValue == true
            TimelineGlyph(kind: collapsed && locked ? .locked : symbol, size: EditorTimelineLabelMetrics.icon)
                .foregroundStyle(collapsed && locked ? EditorTheme.focus : tint)
                .frame(width: EditorTimelineLabelMetrics.icon, height: EditorTimelineLabelMetrics.icon)
                .accessibilityHidden(true)
            if !collapsed {
                Text(appLocalized(title))
                    .font(.appUI(size: 11.5, weight: emphasized ? .semibold : .medium))
                    .foregroundStyle(EditorTheme.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.86)
                    .allowsTightening(true)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity.combined(with: .offset(x: -6)))
                HStack(spacing: 0) {
                    if let lock {
                        let label = String(format: appLocalized(locked ? "解锁“%@”" : "锁定“%@”"), appLocalized(title))
                        Button { lock.wrappedValue.toggle() } label: {
                            TimelineGlyph(kind: locked ? .locked : .unlocked, size: 14)
                                .foregroundStyle(locked ? EditorTheme.focus : EditorTheme.secondaryText.opacity(isHovered ? 1 : 0.74))
                                .frame(width: 20, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: EditorInterfaceRadius.control))
                        .help(label)
                        .accessibilityLabel(label)
                        .accessibilityAddTraits(.isToggle)
                        .accessibilityValue(appLocalized(locked ? "已锁定" : "未锁定"))
                    }
                    if let onHide {
                        let hint = showsFilm.map { appLocalized($0 ? "隐藏画面缩略图，仅显示波形" : "显示画面缩略图与波形") }
                            ?? String(format: appLocalized("隐藏“%@”轨道；效果仍然生效"), appLocalized(title))
                        Button(action: onHide) {
                            TimelineGlyph(kind: showsFilm == false ? .eyeOff : .eye, size: 15)
                                .foregroundStyle(EditorTheme.secondaryText)
                                .frame(width: 20, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: EditorInterfaceRadius.control))
                        .help(hint)
                        .accessibilityLabel(hint)
                    } else if reservesMenu {
                        Color.clear.frame(width: 20, height: 1)
                    } else if let count, count > 0 {
                        EditorTimelineLabelCount(count: count)
                            .frame(minWidth: lock == nil ? 0 : 20)
                    }
                }
            }
        }
        .padding(.leading, collapsed ? EditorTimelineLabelMetrics.collapsedInset : horizontalInset)
        .padding(.trailing, collapsed ? 0 : 5)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .clipped()
        .overlay(alignment: .leading) {
            if let fold {
                Button(action: fold) {
                    TimelineGlyph(kind: .down, size: 10)
                        .rotationEffect(.degrees(folded ? -90 : 0))
                        .foregroundStyle(isHovered ? EditorTheme.primaryText : EditorTheme.tertiaryText)
                        .padding(.leading, 2)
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
        .help(appLocalized(title))
        .onHover { isHovered = $0 }
    }
}

/// One geometry for every row in the label column, so icons, chevrons,
/// names and counts sit on the same verticals whatever the row kind.
enum EditorTimelineLabelMetrics {
    static let inset: CGFloat = 12
    static let icon: CGFloat = 15
    static let spacing: CGFloat = 4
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
        // Only the visible viewport spans these rows. Keep guides as simple
        // rectangles so resizing can stretch them without allocating a new
        // viewport-sized render target on each frame.
        var guides: [CGFloat] = []
        var top = timelineRulerHeight
        func append(_ height: CGFloat) {
            top += height
            guides.append(top)
        }
        func post(_ lanes: [TimelineLane]) {
            for lane in lanes {
                let count = lane.holdsClips ? max(1, laneRows(lane).count) : 1
                let pitch = rowPitch(for: lane)
                for _ in 0..<count { append(pitch) }
            }
        }
        post(upperLanes)
        let pictureY = top
        let pictureHeight = primaryTimelineHeight
        append(pictureHeight)
        if showsCameraSyncTimeline { append(cameraSyncTimelineHeight) }
        if showsZoomTimeline || motionGroupFolded { append(zoomTimelineHeight) }
        if showsScreenMotionTimeline { append(motionTimelineHeight) }
        if showsCameraMotionTimeline { append(motionTimelineHeight) }
        post(lowerLanes)
        return ZStack(alignment: .topLeading) {
            Rectangle().fill(EditorTheme.chrome(0.026))
                .frame(height: pictureHeight)
                .padding(.leading, labelWidth)
                .offset(y: pictureY)
            ForEach(guides.indices, id: \.self) { index in
                Rectangle().fill(EditorTheme.chrome(0.085))
                    .frame(height: 0.5)
                    .offset(y: guides[index] - 0.5)
            }
            Rectangle().fill(EditorTheme.chrome(0.07))
                .frame(width: 0.5)
                .offset(x: labelWidth - 0.5)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// SwiftUI frames, lane dividers and native playhead layers must all see the same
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
