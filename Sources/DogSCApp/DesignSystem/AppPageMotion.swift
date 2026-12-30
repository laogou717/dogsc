import SwiftUI

/// Drive both properties from the same sample, including when a click reverses
/// an unfinished transition. Ease through the panel colour so two text-heavy
/// pages are never both at half strength.
struct AppPageMotion: ViewModifier, Animatable {
    static let animation = Animation.timingCurve(0.25, 0.18, 0.2, 1, duration: 0.175)
    var visibility: Double
    var shift: CGFloat
    var vertical = false
    var fadesThroughBackground = false

    nonisolated var animatableData: AnimatablePair<Double, CGFloat> {
        get { .init(visibility, shift) }
        set { visibility = newValue.first; shift = newValue.second }
    }

    func body(content: Content) -> some View {
        // Replaced pages often have headings at exactly the same coordinates.
        // Limit their overlap to the centre 12% of travel without a blank frame.
        let opacity = fadesThroughBackground ? max(0, (visibility - 0.44) / 0.56) : visibility * visibility
        // These are already interpolated. A second implicit opacity animation
        // would keep chasing the previous frame after the slide has finished.
        content.animation(nil) { layer in
            layer.offset(x: vertical ? 0 : shift, y: vertical ? shift : 0)
                .opacity(opacity)
        }
    }
}

// One persistent highlight follows the selected button's actual localized bounds.
private struct AppSelectionBounds: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

/// In-place changes keep the same native fields, list IDs and scroll targets.
private struct AppContentReveal<Trigger: Equatable & Sendable>: ViewModifier {
    let trigger: Trigger
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let startOpacity = reduceMotion ? 1.0 : 0.55
        content.keyframeAnimator(initialValue: 1.0, trigger: trigger) { layer, opacity in
            layer.opacity(opacity)
        } keyframes: { _ in
            MoveKeyframe(startOpacity)
            CubicKeyframe(1.0, duration: 0.14)
        }
    }
}

extension View {
    func appContentReveal(on trigger: some Equatable & Sendable) -> some View {
        modifier(AppContentReveal(trigger: trigger))
    }

    func appSelectionAnchor(_ selected: Bool) -> some View {
        anchorPreference(key: AppSelectionBounds.self, value: .bounds) { selected ? $0 : nil }
    }

    func appSelectionIndicator<Value: Equatable, Indicator: View>(
        _ selection: Value, animation: Animation? = SpringMotion.panel, @ViewBuilder indicator: () -> Indicator
    ) -> some View {
        modifier(AppSelectionIndicator(selection: selection, animation: animation, indicator: indicator()))
    }

    /// Animate just the shared thumb, including changes from shortcuts or
    /// bindings. No animation transaction is needed around the document edit.
    func appSegmentedThumb(_ selection: some Equatable, cornerRadius: CGFloat = 7) -> some View {
        appSelectionIndicator(selection, animation: SpringMotion.snappy) {
            EditorRaisedThumb(shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
    }
}

private struct AppSelectionIndicator<Value: Equatable, Indicator: View>: ViewModifier {
    let selection: Value
    let animation: Animation?
    let indicator: Indicator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.backgroundPreferenceValue(AppSelectionBounds.self) { anchor in
            GeometryReader { proxy in
                if let anchor {
                    let rect = proxy[anchor]
                    indicator
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                        .animation(reduceMotion ? nil : animation, value: selection)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// A single mounted destination for pages that own tasks or native controls.
/// Only the arriving page moves. The retiring page loses focus and fades in place.
struct AppPageSwap<ID: Hashable, Page: View>: View {
    let id: ID
    let from: Edge
    @ViewBuilder var content: Page
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .topLeading) {
            content
                .id(id)
                .transition(AppPageTransition(edge: from))
        }
        .clipped()
        .animation(reduceMotion ? nil : AppPageMotion.animation, value: id)
    }
}

private struct AppPageTransition: Transition {
    let edge: Edge

    func body(content: Content, phase: TransitionPhase) -> some View {
        let vertical = edge == .top || edge == .bottom
        let shift: CGFloat = edge == .leading || edge == .top ? -12 : 12
        content
            .modifier(AppPageMotion(visibility: phase.isIdentity ? 1 : 0,
                                    shift: phase == .willAppear ? shift : 0,
                                    vertical: vertical, fadesThroughBackground: true))
            .allowsHitTesting(phase.isIdentity)
            .accessibilityHidden(!phase.isIdentity)
    }
}

/// Match the Mono shelf's small, staggered replacement. Apply only to
/// changing labels/pages, never to individual tokens in a live reply.
extension AnyTransition {
    static var monoReplacement: AnyTransition {
        if SpringMotion.reducesMotion { return .identity }
        let enter = Animation.timingCurve(0.19, 0.78, 0.22, 1, duration: 0.18).delay(0.065)
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(y: 4)).animation(enter),
            removal: .opacity.animation(.easeOut(duration: 0.075))
        )
    }
}
