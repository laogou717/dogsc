import Observation
import SwiftUI

/// Owns only the sleep cover animation. Playback and Metal retirement stay
/// with their native owners; the completion releases a frozen drawable.
@MainActor
@Observable
final class EditorCanvasSleepPresentation {
    private(set) var opacity: Double = 0
    @ObservationIgnored private var animationRevision: UInt64 = 0
    @ObservationIgnored private var isAnimating = false
    @ObservationIgnored private var pendingCompletion: (() -> Void)?

    var isPresenting: Bool { opacity > 0 || isAnimating }

    func setCovered(_ covered: Bool, reducesMotion: Bool, completion: @escaping () -> Void) {
        pendingCompletion = completion
        let target = covered ? 1.0 : 0.0
        guard target != opacity else {
            // A second loss of focus during the same fade replaces the native
            // completion, but must still wait for that fade to finish.
            if !isAnimating { finishPendingCompletion() }
            return
        }

        animationRevision &+= 1
        let revision = animationRevision
        isAnimating = true
        let animation: Animation? = reducesMotion ? nil : .easeInOut(duration: 0.26)
        withAnimation(animation, completionCriteria: .removed) {
            opacity = target
        } completion: { [weak self] in
            guard let self, self.animationRevision == revision else { return }
            self.isAnimating = false
            self.finishPendingCompletion()
        }
    }

    func invalidate() {
        animationRevision &+= 1
        pendingCompletion = nil
        isAnimating = false
    }

    private func finishPendingCompletion() {
        let completion = pendingCompletion
        pendingCompletion = nil
        completion?()
    }
}
