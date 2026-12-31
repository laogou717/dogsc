import Foundation

public enum CameraContentFill {
    public static let edgeOverscanScale = 1.01

    public static func layout(
        sourceWidth: Double,
        sourceHeight: Double,
        target: CompositionRect,
        focus: NormalizedPoint = NormalizedPoint(x: 0.5, y: 0.5),
        contentScale: Double = 1,
        overscan: Double = edgeOverscanScale
    ) -> CameraContentFillLayout? {
        guard sourceWidth.isFinite,
              sourceHeight.isFinite,
              target.x.isFinite,
              target.y.isFinite,
              target.width.isFinite,
              target.height.isFinite,
              sourceWidth > 0,
              sourceHeight > 0,
              target.width > 0,
              target.height > 0
        else { return nil }

        let sourceZoom = min(max(contentScale.isFinite ? contentScale : 1, 1), 4)
        let scale = max(
            target.width / sourceWidth,
            target.height / sourceHeight
        ) * overscan * sourceZoom
        let visibleSourceWidth = target.width / scale
        let visibleSourceHeight = target.height / scale
        let focusX = min(max(focus.x.isFinite ? focus.x : 0.5, 0), 1)
        let focusY = min(max(focus.y.isFinite ? focus.y : 0.5, 0), 1)
        let visibleSource = CompositionRect(
            x: (sourceWidth - visibleSourceWidth) * focusX,
            y: (sourceHeight - visibleSourceHeight) * focusY,
            width: visibleSourceWidth,
            height: visibleSourceHeight
        )
        return CameraContentFillLayout(
            source: CompositionRect(
                x: 0,
                y: 0,
                width: sourceWidth,
                height: sourceHeight
            ),
            target: target,
            visibleSource: visibleSource
        )
    }
}

public struct CameraContentFillLayout: Equatable, Sendable {
    public let source: CompositionRect
    public let target: CompositionRect
    public let visibleSource: CompositionRect

    init(
        source: CompositionRect,
        target: CompositionRect,
        visibleSource: CompositionRect
    ) {
        self.source = source
        self.target = target
        self.visibleSource = visibleSource
    }

    public var mirrorAxisX: Double { target.midX }

}
