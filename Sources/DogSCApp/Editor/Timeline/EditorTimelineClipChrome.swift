import SwiftUI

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
    func timelineSlotOffset(x: CGFloat, y: CGFloat = 0, reordering: Bool) -> some View {
        animation(reordering && !RecorderMotion.reduces
                  ? TimelineReflow.animation : nil) { layer in
            layer.offset(x: x)
        }
        .offset(y: y)
    }
}
