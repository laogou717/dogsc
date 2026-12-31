import AppKit
import SwiftUI

/// Titles and stickers share the full-row hit area, feedback, and disclosure.
struct EditorShelfFolder<Sample: View>: View {
    let name: String
    let open: Bool
    let height: CGFloat
    let toggle: () -> Void
    @ViewBuilder let sample: () -> Sample
    @State private var hovered = false

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 9) {
                AppLineIcon(kind: .folder, size: 17).foregroundStyle(open ? EditorTheme.focus : EditorTheme.bodyText)
                Text(appLocalized(name))
                    .font(.appUI(size: 12.5, weight: .semibold))
                    .foregroundStyle(open ? EditorTheme.focus : EditorTheme.primaryText)
                    .lineLimit(1).minimumScaleFactor(0.88)
                Spacer(minLength: 0)
                sample()
                    .frame(width: 105, height: height)
                    .accessibilityHidden(true).allowsHitTesting(false)
                AppLineIcon(kind: .chevron, size: 14)
                    .foregroundStyle(open ? EditorTheme.focus : EditorTheme.secondaryText)
                    .rotationEffect(.degrees(open ? 90 : 0))
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity).frame(height: height)
            .background(open ? EditorTheme.selectionWash : hovered ? EditorTheme.hairline : EditorTheme.controlWell,
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.editorToolbarPress)
        .onHover { hovered = $0 }
        .accessibilityLabel(appLocalized(name))
        .accessibilityValue(appLocalized(open ? "已展开" : "已收起"))
    }
}

/// Observe the entire visible card, without competing
/// with the tap, drag or context menu attached to the artwork.
struct EditorShelfHoverArea: NSViewRepresentable {
    @Binding var hovered: Bool

    func makeNSView(context: Context) -> Observer {
        let view = Observer()
        view.addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited],
                                            owner: view, userInfo: nil))
        return view
    }

    func updateNSView(_ view: Observer, context: Context) {
        view.onHover = { hovered = $0 }
    }

    final class Observer: NSView {
        var onHover: ((Bool) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func mouseEntered(with event: NSEvent) { onHover?(true) }
        override func mouseExited(with event: NSEvent) { onHover?(false) }
    }
}
