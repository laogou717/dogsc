import Foundation

/// The capsule stays compact at rest. During its SwiftUI spring, the native
/// window only supplies drawing room; it does not animate or mask the capsule.
struct RecorderIslandLayout: Equatable {
    let canvasSize: CGSize
    let placementSize: CGSize

    // The clock is also the collapse control. Keep its centre under the
    // pointer, even on a fast double click. During the spring the ink moves
    // within its canvas. At rest the native window takes over the offset.
    static let full = CGSize(width: 300, height: 48)
    static let mini = CGSize(width: 162, height: 40)
    static func clockOffset(_ size: CGSize) -> CGFloat {
        guard size == mini else { return 0 }
        let clockCenter = 8 + CGFloat(90) / 2
        let compactCenter = 4 + CGFloat(70) / 2
        return (mini.width - full.width) / 2 + clockCenter - compactCenter
    }

    static func compact(_ size: CGSize) -> Self {
        Self(canvasSize: size, placementSize: size)
    }

    static func morph(
        from oldSize: CGSize,
        to newSize: CGSize,
        retaining current: Self
    ) -> Self {
        let peak = CGSize(
            width: max(oldSize.width, newSize.width, current.placementSize.width),
            height: max(oldSize.height, newSize.height, current.placementSize.height)
        )
        // Reserve overshoot only during the size spring. Retargeting must
        // never shrink a running animation's canvas.
        return Self(
            canvasSize: CGSize(
                width: max(current.canvasSize.width, peak.width + 2 * max(16, ceil(peak.width * 0.05))),
                height: max(current.canvasSize.height, peak.height + 32)
            ),
            placementSize: peak
        )
    }
}
