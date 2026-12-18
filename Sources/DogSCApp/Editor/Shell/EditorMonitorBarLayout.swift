import SwiftUI

/// Keep playback at the physical centre, allowing only the minimum shift
/// needed to fit a wider side group. The caller handles very narrow widths.
struct EditorMonitorBarLayout: Layout {
    let width: CGFloat
    var height: CGFloat = EditorCanvasBarMetrics.height
    private let gap: CGFloat = 12

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let controls = subviews.reduce(CGFloat.zero) { $0 + $1.sizeThatFits(.unspecified).width }
        let available = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? width
        return CGSize(width: max(available, controls + 2 * gap), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let leading = subviews[0].sizeThatFits(.unspecified).width
        let transport = subviews[1].sizeThatFits(.unspecified).width
        let trailing = subviews[2].sizeThatFits(.unspecified).width
        let leftLimit = bounds.minX + leading + gap
        let rightLimit = bounds.maxX - trailing - gap - transport
        let transportX = min(max(bounds.midX - transport / 2, leftLimit), rightLimit)

        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: .unspecified)
        subviews[1].place(at: CGPoint(x: transportX, y: bounds.midY), anchor: .leading, proposal: .unspecified)
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: .unspecified)
    }
}
