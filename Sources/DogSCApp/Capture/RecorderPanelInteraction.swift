import AppKit
import SwiftUI

/// Native buttons own nearly all of the compact bar. Reserve an explicit
/// SwiftUI target for the root's WindowDragGesture instead of requiring the
/// user to find a few pixels between buttons. The shadow remains click-through.
struct RecorderDragGrip: View {
    @State private var gripping = false
    var height: CGFloat = 40
    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<2, id: \.self) { i in
                Capsule().fill(gripping ? EditorTheme.accent : EditorTheme.tertiaryText.opacity(0.72))
                    .frame(width: 1.6, height: (i == 0 ? 13 : 9) + (gripping ? 3 : 0))
            }
        }
        .frame(width: 22, height: height)
        .contentShape(Rectangle())
        .onHover { gripping = $0 }
        .animation(RecorderMotion.quick, value: gripping)
        .help(appLocalized("拖动录制条"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(appLocalized("拖动录制条"))
        .accessibilityIdentifier("recorder.window-drag-grip")
    }
}

/// Background SwiftUI regions must accept the first press just like the
/// recorder's native buttons. Otherwise an inactive panel consumes that press
/// to focus and its WindowDragGesture cannot start until the next attempt.
final class RecorderHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
