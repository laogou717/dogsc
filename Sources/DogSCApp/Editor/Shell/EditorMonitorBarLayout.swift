import SwiftUI

/// The three groups share a row under the monitor. Let the row grow beyond a
/// narrow picture before moving the transport away from the picture's centre.
struct EditorMonitorBarLayout: Layout {
    let canvasWidth: CGFloat
    let availableWidth: CGFloat
    var height: CGFloat = EditorCanvasBarMetrics.height
    private let gap: CGFloat = 12

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let leading = subviews[0].sizeThatFits(.unspecified).width
        let transport = subviews[1].sizeThatFits(.unspecified).width
        let trailing = subviews[2].sizeThatFits(.unspecified).width
        let middle = transport + 2 * gap
        let centeredWidth = 2 * max(leading, trailing) + middle
        let minimumWidth = leading + middle + trailing
        let width = max(minimumWidth, min(availableWidth, max(canvasWidth, centeredWidth)))
        return CGSize(width: width, height: height)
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
