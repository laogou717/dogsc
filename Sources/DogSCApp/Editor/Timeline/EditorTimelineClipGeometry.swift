import CoreGraphics

/// The picture and compact waveform share one clip and one edit boundary.
enum EditorTimelineClipGeometry {
    static let contentInset: CGFloat = 0
    static let waveformBandFraction: CGFloat = 0.32
    static let corner: CGFloat = 6
    static let halfGap: CGFloat = 1

    static func face(_ frame: CGRect) -> CGRect {
        frame.insetBy(dx: min(halfGap, max(0, (frame.width - 1) / 2)), dy: 0)
    }

    /// Local coordinates of the part of a clip that can receive pointer input.
    /// A long clip can be tens of thousands of points wide when zoomed in;
    /// its visual frame must not also become one enormous gesture surface.
    static func interactionRange(
        segmentOriginX: CGFloat,
        segmentWidth: CGFloat,
        documentRange: ClosedRange<CGFloat>
    ) -> ClosedRange<CGFloat> {
        let width = max(segmentWidth, 0)
        let start = min(max(documentRange.lowerBound - segmentOriginX, 0), width)
        let end = min(max(documentRange.upperBound - segmentOriginX, start), width)
        return start...end
    }

    static func waveformBand(in rect: CGRect) -> CGRect {
        let content = rect.insetBy(dx: 0, dy: contentInset)
        let height = max(content.height, 0) * waveformBandFraction
        return CGRect(x: rect.minX, y: content.maxY - height, width: rect.width, height: height)
    }
}


/// A short clip can sit flush against another clip. Only a drag starting
/// in the visible outside grip belongs to it. A click still selects the
/// item directly under the pointer, including on the other side of a cut.
enum TimelineTrimGrip {
    static let minimumInsideWidth: CGFloat = 36
    static let outsideWidth: CGFloat = 7
    static let lineWidth: CGFloat = 1.6
    static let border: CGFloat = 0.8
    static let rim: CGFloat = 1.2
    static let inner: CGFloat = 0.9

    static func bodyHeight(_ height: CGFloat) -> CGFloat {
        min(30, max(1, height - 5))
    }

    static func markHeight(_ height: CGFloat) -> CGFloat {
        min(13, max(2, height * 0.44))
    }

    static func outsideHeight(_ height: CGFloat, primary: Bool = false) -> CGFloat {
        min(height * 0.75, primary ? 30 : 22)
    }

    static func leadingEdge(at point: CGPoint, in rect: CGRect, primary: Bool = false) -> Bool? {
        guard rect.width < minimumInsideWidth,
              abs(point.y - rect.midY) <= outsideHeight(rect.height, primary: primary) / 2 else { return nil }
        if point.x >= rect.minX - outsideWidth && point.x < rect.minX { return true }
        if point.x <= rect.maxX + outsideWidth && point.x > rect.maxX { return false }
        return nil
    }
}
