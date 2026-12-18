import SwiftUI

/// A guided step has a single, continuous outline, including control groups.
/// Maintaining one contour lets Core Animation move the focus between steps.
struct FirstUseTourHighlight: Equatable {
    let radius: CGFloat

    static func rounded(_ radius: CGFloat) -> Self { Self(radius: radius) }
    static let recorderControl = Self(radius: 11)

    func path(in bounds: CGRect) -> CGPath {
        RoundedRectangle(cornerRadius: radius > 0 ? radius : 10, style: .continuous)
            .path(in: bounds).cgPath
    }
}
