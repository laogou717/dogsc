import SwiftUI

/// 时间线片段只使用一套视觉强调层级。它不参与命中、时间换算或手势分发，
/// 只负责让默认、悬停、选中和正在编辑四种状态清楚且互不叠加。
enum EditorTimelineClipEmphasis: Equatable {
    case idle
    case hovered
    case selected
    case editing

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

    var handleOpacity: Double {
        switch self {
        case .idle: 0
        case .hovered, .selected, .editing: 1
        }
    }

    /// Track-colour wash for effect clips (light appearance).
    var trackLightFillOpacity: Double {
        switch self {
        case .idle: 0.22
        case .hovered: 0.28
        case .selected: 0.28
        case .editing: 0.32
        }
    }

    /// Track-colour wash for effect clips (dark appearance).
    var trackDarkFillOpacity: Double {
        switch self {
        case .idle: 0.20
        case .hovered: 0.26
        case .selected: 0.26
        case .editing: 0.30
        }
    }

    /// The primary recording card stays neutral graphite.
    var primaryNeutralFillOpacity: Double {
        switch self {
        case .idle: 0.035
        case .hovered: 0.05
        case .selected: 0.065
        case .editing: 0.07
        }
    }

    var showsHandles: Bool { self != .idle }

}

extension EditorConsolePalette {
    /// The primary recording card (`屏幕录制`) is neutral: the filmstrip and
    /// waveform are the content, and black is the editor's primary colour.
    func primaryTimelineSurface(_ emphasis: EditorTimelineClipEmphasis) -> Color {
        EditorTheme.chrome(emphasis.primaryNeutralFillOpacity)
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
