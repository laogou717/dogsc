import SwiftUI

/// The clock is also the collapse control. Keep its centre under the
/// pointer, including on a fast second click while the panel is moving.
enum RecorderIslandLayout {
    static let full = CGSize(width: 300, height: 48)
    static let mini = CGSize(width: 162, height: 40)
    static func clockOffset(_ size: CGSize) -> CGFloat {
        if size.height == full.height,
           size.width == full.width + keyboardWidth || size.width == full.width + keyboardWidth + warningWidth {
            return keyboardWidth / 2
        }
        guard size.height == mini.height,
              size.width == mini.width || size.width == mini.width + keyboardWidth else { return 0 }
        let clockCenter = 8 + CGFloat(90) / 2
        let compactCenter = 4 + CGFloat(70) / 2
        return (size.width - full.width) / 2 + clockCenter - compactCenter
    }

    static let warningWidth: CGFloat = 24

    static let keyboardWidth: CGFloat = 22

    static func liveSize(compact: Bool, warning: Bool, keyboard: Bool = false) -> CGSize {
        let base = compact && !warning ? mini : full
        let width = base.width + (warning ? warningWidth : 0) + (keyboard ? keyboardWidth : 0)
        return CGSize(width: width, height: base.height)
    }

    /// Drive the real controls from the presented width. A second animation
    /// clock would allow the counter to cover the outgoing pause key.
    static func expansion(at width: CGFloat, keyboard: Bool = false) -> CGFloat {
        let toolsWidth = width - (keyboard ? keyboardWidth : 0)
        return min(1, max(0, (toolsWidth - mini.width) / (full.width - mini.width)))
    }

    static func interpolate(from: CGRect, to: CGRect, fraction: Double) -> CGRect {
        let t = min(1, max(0, fraction))
        let q = 1 - pow(1 - t, 4) * (1 + 3 * t)
        func edge(_ a: CGFloat, _ b: CGFloat) -> CGFloat { (a + (b - a) * q).rounded() }
        return CGRect(x: edge(from.minX, to.minX), y: edge(from.minY, to.minY),
                      width: edge(from.width, to.width), height: edge(from.height, to.height))
    }
}

/// Measure both natural widths even when the current window is narrower.
/// Only the left side is cropped in flight. The action and the grip stay
/// on the right edge of the live window, with ordinary AppKit hit testing.
struct RecorderBarRow<Leading: View, Trailing: View>: View {
    let height: CGFloat
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 0, content: leading)
                .frame(height: height)
                .recorderSegment()
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .clipped()
            HStack(spacing: 0, content: trailing)
                .frame(height: height)
                .recorderSegment()
        }
    }
}

struct RecorderBarSize: PreferenceKey {
    static let defaultValue = CGSize.zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        value = CGSize(width: value.width + next.width, height: max(value.height, next.height))
    }
}

extension View {
    func recorderSegment() -> some View {
        fixedSize().background {
            GeometryReader { geometry in
                Color.clear.preference(key: RecorderBarSize.self, value: geometry.size)
            }
        }
    }
}

private struct RecorderControlArrival: ViewModifier {
    let opacity: Double

    func body(content: Content) -> some View {
        content.opacity(opacity)
    }
}

extension AnyTransition {
    /// The outgoing view has the previous window's size. Retire it before
    /// the first resize so its rightmost control can never cross the edge.
    static var barControls: AnyTransition {
        guard !RecorderMotion.reduces else { return .identity }
        return .asymmetric(
            insertion: .modifier(active: RecorderControlArrival(opacity: 0.60),
                                 identity: RecorderControlArrival(opacity: 1))
                .animation(.easeOut(duration: 0.125)),
            removal: .identity
        )
    }
}
