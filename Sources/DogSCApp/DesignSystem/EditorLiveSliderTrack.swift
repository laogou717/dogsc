import AppKit
import SwiftUI

/// A slider can also follow a high-frequency external input (wheel, pinch
/// or overview grip). The original EditorSlider owns gestures, keyboard
/// focus and accessibility. Only the thumb and rail need repainting here.
@MainActor
final class EditorSliderPosition {
    weak var track: EditorLiveSliderTrack.Track?
    var fraction: CGFloat { didSet { track?.move(to: fraction) } }
    init(_ fraction: CGFloat) { self.fraction = fraction }
}

struct EditorLiveSliderTrack: NSViewRepresentable {
    let position: EditorSliderPosition
    let engaged: Bool
    let dragging: Bool
    @Environment(\.colorScheme) private var scheme

    func makeNSView(context: Context) -> Track { Track() }
    func updateNSView(_ view: Track, context: Context) {
        position.track = view
        view.configure(fraction: position.fraction, engaged: engaged, dragging: dragging, scheme: scheme)
    }

    final class Track: NSView {
        private let rail = CALayer(), ink = CALayer(), thumb = CALayer()
        private var fraction: CGFloat = 0

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            for item in [rail, ink, thumb] { layer?.addSublayer(item) }
            rail.cornerRadius = 1.5
            ink.cornerRadius = 1.5
            thumb.bounds = CGRect(x: 0, y: 0, width: 14, height: 14)
            thumb.cornerRadius = 7
            thumb.borderWidth = 0.5
            thumb.shadowOpacity = 0.18
            thumb.shadowOffset = CGSize(width: 0, height: -1)
            thumb.shadowRadius = 1.5
            thumb.shadowPath = CGPath(ellipseIn: thumb.bounds, transform: nil)
        }
        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func layout() {
            super.layout()
            move(to: fraction)
        }

        func configure(fraction: CGFloat, engaged: Bool, dragging: Bool, scheme: ColorScheme) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            appearance?.performAsCurrentDrawingAppearance {
                rail.backgroundColor = NSColor(EditorTheme.sliderRail).cgColor
                ink.backgroundColor = NSColor(EditorTheme.sliderInk).cgColor
                thumb.backgroundColor = NSColor(EditorTheme.sliderThumb).cgColor
                thumb.borderColor = NSColor(EditorTheme.chrome(engaged ? 0.28 : 0.12)).cgColor
            }
            let size: CGFloat = dragging ? 1.12 : 1
            thumb.setAffineTransform(CGAffineTransform(scaleX: size, y: size))
            move(to: fraction)
            CATransaction.commit()
        }

        func move(to fraction: CGFloat) {
            self.fraction = fraction
            let x = 7 + min(max(fraction, 0), 1) * max(1, bounds.width - 14)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            rail.frame = CGRect(x: 0, y: bounds.midY - 1.5, width: bounds.width, height: 3)
            ink.frame = CGRect(x: 0, y: rail.frame.minY, width: x, height: 3)
            thumb.position = CGPoint(x: x, y: bounds.midY)
            CATransaction.commit()
        }
    }
}
