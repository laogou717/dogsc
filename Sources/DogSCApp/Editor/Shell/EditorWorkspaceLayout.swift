import Foundation
import SwiftUI

struct EditorWorkspaceLayout: Equatable {
    static let minimumWindowSize = CGSize(width: 840, height: 600)

    let compression: CGFloat
    let compactTimelineControls: Bool
    let iconOnlyTimelineControls: Bool

    init(size: CGSize, screenSize: CGSize? = nil) {
        let windowPressure = max((1320 - size.width) / 240, (820 - size.height) / 220)
        let screenPressure = screenSize.map {
            max((2048 - $0.width) / 640, (1200 - $0.height) / 260)
        } ?? 0
        let clamped = min(max(max(windowPressure, screenPressure), 0), 1)
        let quantized = (clamped * 100).rounded() / 100
        self.compression = quantized
        let compact = quantized > 0
        self.compactTimelineControls = compact && size.width < 1320
        self.iconOnlyTimelineControls = compact && size.width < 1120
    }

    var outerInset: CGFloat { value(regular: 16, compact: 10) }
    var timelineGap: CGFloat { value(regular: 12, compact: 8) }

    func value(regular: CGFloat, compact: CGFloat) -> CGFloat {
        regular + (compact - regular) * compression
    }

    func maximumTimelineHeight(availableHeight: CGFloat) -> CGFloat {
        max(150, availableHeight - 338, min(302, availableHeight - 252))
    }

    func timelineHeight(preferred: CGFloat?, availableHeight: CGFloat) -> CGFloat {
        let surrounding = timelineGap + outerInset
        let budget = max(availableHeight - value(regular: 320, compact: 260) - surrounding, 170)
        let maximum = maximumTimelineHeight(availableHeight: availableHeight)
        let compactBudget = max(min(budget, availableHeight * 0.44), min(maximum, 302))
        return min(maximum,
                   (preferred ?? value(regular: 300, compact: 228)).rounded(.up),
                   value(regular: budget, compact: compactBudget))
    }
}

struct EditorPanelLayout: Equatable {
    static let defaultLibraryWidth: Double = 316
    let hasBin: Bool
    let hasInspector: Bool
    let leading: CGFloat
    let trailing: CGFloat

    init(width: CGFloat, rail: CGFloat, library: CGFloat?, inspector: CGFloat?, preferBin: Bool) {
        let budget = width - 402
        let minimumBin = rail + 251
        let shareSpace = budget < minimumBin + EditorInspectorSizing.minimumContentWidth
        hasBin = library != nil && (inspector == nil || !shareSpace || preferBin)
        hasInspector = inspector != nil && !(shareSpace && hasBin)
        trailing = hasInspector ? min(EditorInspectorSizing.clampedContentWidth(inspector ?? 0),
                                      budget - (hasBin ? minimumBin : rail)) : 0
        leading = hasBin ? min(rail + 1 + max(250, min(480, library ?? 0)), budget - trailing) : rail
    }
}
