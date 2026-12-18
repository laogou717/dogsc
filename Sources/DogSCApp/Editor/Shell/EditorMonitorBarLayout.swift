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


/// Size only the control rows from the proposed width. A single set of
/// controls follows the window without a second layout or preference pass.
struct EditorMonitorFooterLayout: Layout {
    let focused: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 0
        let stacked = EditorCanvasBarMetrics.stacked(width: width, focused: focused)
        return CGSize(width: width, height: EditorCanvasBarMetrics.controlsHeight(stacked: stacked))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

/// Keep the five groups mounted across the one-row / two-row breakpoint.
/// In particular, a zoom must not detach the clock, preview quality switch
/// or volume slider halfway through a resize.
struct EditorProgrammeBarLayout: Layout {
    private enum Slot: Int {
        case clock, playback, level, framing, review, leftRule, rightRule
    }

    struct Widths {
        let clock, playback, level, framing, review: CGFloat
        private let separator: CGFloat = 25
        private let gap: CGFloat = 12

        var minimum: CGFloat {
            max(480, clock + level + playback + 2 * gap, framing + review + 4)
        }

        func stacked(_ width: CGFloat) -> Bool {
            EditorCanvasBarMetrics.stacked(width: width, focused: false)
                || width < clock + framing + playback + review + level + 2 * (separator + gap)
        }

        func centres(width: CGFloat) -> (playback: CGFloat, framing: CGFloat, review: CGFloat) {
            let twoRows = stacked(width)
            let left = twoRows ? 0 : clock + separator
            let right = twoRows ? width : width - level - separator
            let lower = (twoRows ? clock : left + framing) + gap + playback / 2
            let upper = (twoRows ? width - level : right - review) - gap - playback / 2
            return (min(max(lower, width / 2), upper), left + framing / 2, right - review / 2)
        }
    }

    func makeCache(subviews: Subviews) -> Widths {
        func width(_ slot: Slot) -> CGFloat { subviews[slot.rawValue].sizeThatFits(.unspecified).width }
        return Widths(clock: width(.clock), playback: width(.playback), level: width(.level),
                      framing: width(.framing), review: width(.review))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Widths) -> CGSize {
        let width = max(cache.minimum, proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 0)
        return CGSize(width: width, height: EditorCanvasBarMetrics.controlsHeight(stacked: cache.stacked(width)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Widths) {
        let row = bounds.minY + EditorCanvasBarMetrics.height / 2
        let twoRows = cache.stacked(bounds.width)
        let tools = twoRows ? bounds.maxY - EditorCanvasBarMetrics.tools / 2 : row
        let centres = cache.centres(width: bounds.width)
        func place(_ slot: Slot, _ x: CGFloat, _ y: CGFloat, _ size: ProposedViewSize = .unspecified) {
            subviews[slot.rawValue].place(at: CGPoint(x: bounds.minX + x, y: y), anchor: .center, proposal: size)
        }
        place(.clock, cache.clock / 2, row)
        place(.playback, centres.playback, row)
        place(.level, bounds.width - cache.level / 2, row)
        place(.framing, centres.framing, tools)
        place(.review, centres.review, tools)
        let rule = twoRows ? ProposedViewSize.zero : ProposedViewSize(width: 1, height: 16)
        place(.leftRule, cache.clock + 12.5, row, rule)
        place(.rightRule, bounds.width - cache.level - 12.5, row, rule)
    }
}
