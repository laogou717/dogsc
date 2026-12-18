import SwiftUI

/// 时间线片段只使用一套视觉强调层级。它不参与命中、时间换算或手势分发，
/// 只负责让默认、悬停、选中和正在编辑四种状态清楚且互不叠加。
enum EditorTimelineClipEmphasis: Equatable {
    case idle
    case hovered
    case selected
    case editing

    var active: Bool { self == .selected || self == .editing }
    var label: Color { active ? EditorTheme.onAccentFill : EditorTheme.primaryText }
    var wave: Color { active ? EditorTheme.onAccentFill : EditorTheme.secondaryText }
    var detail: Color { active ? EditorTheme.onAccentFill : EditorTheme.bodyText }

    static func resolve(
        isEditing: Bool,
        isSelected: Bool,
        isHovered: Bool
    ) -> Self {
        if isEditing { return .editing }
        if isSelected { return .selected }
        if isHovered { return .hovered }
        return .idle
    }

}

/// A momentary seam marks the committed edit, independently of the hit
/// targets. Reducing motion keeps the seam still for the same short beat.
struct TimelineSeamCue: Identifiable {
    enum Kind { case split, ripple }
    let id = UUID()
    let time: TimeInterval
    let kind: Kind
}

struct TimelineSeamFlash: View {
    let kind: TimelineSeamCue.Kind
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var ended = false

    var body: some View {
        ZStack {
            Capsule().fill(EditorTheme.accent)
                .frame(width: 2)
            ForEach([-1, 1], id: \.self) { side in
                Capsule().fill(EditorTheme.accent.opacity(0.65))
                    .frame(width: 1.5)
                    .padding(.vertical, 5)
                    .offset(x: CGFloat(side) * ((kind == .split) == ended ? 9 : 2))
            }
        }
        .opacity(ended ? 0 : 1)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeOut(duration: 0.24)) { ended = true }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

extension View {
    /// Only neighbours displaced by a reorder ease into position. The grabbed
    /// clip, target seam, trim edges and time-to-pixel mapping stay synchronous.
    func timelineSlotOffset(x: CGFloat, y: CGFloat = 0, reordering: Bool) -> some View {
        animation(reordering && !RecorderMotion.reduces
                  ? TimelineReflow.animation : nil) { layer in
            layer.offset(x: x)
        }
        .offset(y: y)
    }
}
