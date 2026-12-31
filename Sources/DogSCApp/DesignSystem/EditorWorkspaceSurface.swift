import SwiftUI
import RecorderCore

struct EditorFloatingSurface: ViewModifier {
    var cornerRadius: CGFloat = EditorInterfaceRadius.floating

    func body(content: Content) -> some View {
        content
            .background(EditorTheme.panelSurface)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                EditorIslandEdge(shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
            .shadow(color: EditorTheme.softShadow.opacity(0.6), radius: 12, y: 4)
    }
}

struct EditorIslandEdge<S: InsettableShape>: View {
    let shape: S
    var body: some View {
        shape.strokeBorder(EditorTheme.islandOutline, lineWidth: 1)
            .allowsHitTesting(false)
    }
}

enum EditorSwapTiming {
    static var crossfade: Animation { .easeOut(duration: 0.16) }
    static var layout: Animation? {
        SpringMotion.standard
    }
}

func editorSwapEdge<T: Equatable>(from old: T, to new: T, in order: [T], vertical: Bool = false) -> Edge {
    let forward = (order.firstIndex(of: new) ?? 0) >= (order.firstIndex(of: old) ?? 0)
    return vertical ? (forward ? .bottom : .top) : (forward ? .trailing : .leading)
}

extension AnyTransition {
    static func editorSwap(edge: Edge) -> AnyTransition {
        guard !SpringMotion.reducesMotion else { return .identity }
        let shift: CGSize = switch edge {
        case .leading: CGSize(width: -6, height: 0)
        case .trailing: CGSize(width: 6, height: 0)
        case .top: CGSize(width: 0, height: -6)
        case .bottom: CGSize(width: 0, height: 6)
        }
        return .asymmetric(
            insertion: .offset(shift).combined(with: .opacity)
                .animation(SpringMotion.standard ?? .linear(duration: 0)),
            removal: .opacity.animation(.linear(duration: 0))
        )
    }

}

extension InspectorTab {
    var lineIcon: AppLineIcon.Kind {
        switch self {
        case .frame: .scene
        case .opening: .opening
        case .zoom: .zoom
        case .cursor: .cursorMotion
        case .camera: .camera
        case .audio: .speaker
        }
    }
}

enum EditorWorkspaceGeometry {
    static func aspectRatio(canvas: CanvasStyle, sourceSize: CGSize) -> CGFloat {
        let sourceSize = sourceSize.width > 0 && sourceSize.height > 0 ? sourceSize : CGSize(width: 16, height: 9)
        if let fixed = canvas.resolvedFixedAspectRatio { return CGFloat(fixed) }
        let crop = canvas.crop.clamped()
        return max(sourceSize.width / max(sourceSize.height, 1)
            * CGFloat(crop.width / crop.height), 0.01)
    }
}

struct EditorStageAspectInput: Equatable {
    let ratio: CGFloat
    let isCropping: Bool
    let sourceSize: CGSize

    func morphs(to next: EditorStageAspectInput) -> Bool {
        !SpringMotion.reducesMotion
            && !isCropping && !next.isCropping
            && sourceSize == next.sourceSize
    }
}

struct EditorCanvasAspectMorph: Equatable {
    let id = UUID()
    let from: CGFloat
    let to: CGFloat
    let start: Date

    static var duration: TimeInterval { SpringMotion.canvasMorphDuration }

    func progress(at date: Date) -> Double {
        let linear = min(max(date.timeIntervalSince(start) / Self.duration, 0), 1)
        return SpringMotion.canvasMorphCurve.value(at: linear)
    }

    func value(at date: Date) -> CGFloat {
        let t = CGFloat(progress(at: date))
        guard t < 1 else { return to }
        return exp(log(from) + (log(to) - log(from)) * t)
    }

    static func displayed(
        target: EditorStageAspectInput,
        settled: EditorStageAspectInput?,
        morph: EditorCanvasAspectMorph?,
        at date: Date
    ) -> CGFloat {
        if let morph, morph.to == target.ratio, !target.isCropping { return morph.value(at: date) }
        guard let settled, settled.morphs(to: target) else { return target.ratio }
        return morph?.value(at: date) ?? settled.ratio
    }
}

struct EditorSoftRaisedButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Surface(configuration: configuration)
    }

    private struct Surface: View {
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false
        let configuration: ButtonStyleConfiguration

        var body: some View {
            let pressed = configuration.isPressed && isEnabled
            let hovered = isHovered && isEnabled
            let shape = RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous)
            configuration.label
                .foregroundStyle(EditorTheme.primaryText)
                .background(EditorTheme.chrome(pressed ? EditorStateWash.pressed : hovered ? EditorStateWash.hover : 0.045), in: shape)
                .contentShape(shape)
                .appKeyboardFocus(in: shape, color: EditorTheme.chrome(0.40))
                .opacity(isEnabled ? 1 : 0.38)
                .scaleEffect(pressed ? 0.97 : 1)
                .animation(SpringMotion.contact, value: pressed)
                .onHover { isHovered = $0 }
                .onChange(of: isEnabled) { _, enabled in if !enabled { isHovered = false } }
                .animation(SpringMotion.hover, value: isHovered)
        }
    }
}
