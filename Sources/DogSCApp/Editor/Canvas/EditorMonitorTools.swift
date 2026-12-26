import SwiftUI

/// The overlay is a sibling of the preview. It never reaches the compositor.
struct EditorCompositionGrid: View {
    var body: some View {
        Canvas { graphics, size in
            var thirds = Path()
            for fraction: CGFloat in [1 / 3, 2 / 3] {
                thirds.move(to: .init(x: 0, y: size.height * fraction))
                thirds.addLine(to: .init(x: size.width, y: size.height * fraction))
                thirds.move(to: .init(x: size.width * fraction, y: 0))
                thirds.addLine(to: .init(x: size.width * fraction, y: size.height))
            }
            graphics.stroke(thirds, with: .color(.black.opacity(0.22)), lineWidth: 1.7)
            graphics.stroke(thirds, with: .color(.white.opacity(0.81)), lineWidth: 0.8)
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Listening volume doesn't redraw the monitor or create user edits.
struct EditorListeningLevel: View {
    let playback: EditorPlaybackController
    let compact: Bool
    @State private var level = 1.0
    @State private var lastAudible = 1.0

    var body: some View {
        HStack(spacing: 2) {
            Button {
                if level > 0 { lastAudible = level; level = 0 } else { level = lastAudible }
            } label: {
                AppLineIcon(kind: level == 0 ? .speakerOff : .speaker, size: 16)
                    .foregroundStyle(EditorTheme.bodyText)
                    .frame(width: 26, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.editorToolbarPress)
            .help(appLocalized(level > 0 ? "预览静音" : "恢复预览声音"))
            .accessibilityLabel(appLocalized(level > 0 ? "预览静音" : "恢复预览声音"))
            if !compact {
                EditorSlider(value: $level, range: 0...1, resetValue: 1, formatValue: { "\(Int(($0 * 100).rounded()))%" })
                    .frame(width: 72)
                    .help(appLocalized("预览音量，不影响导出"))
                    .accessibilityLabel(appLocalized("预览音量"))
            }
        }
        .onAppear { level = Double(playback.monitorLevel) }
        .onChange(of: level) { _, next in
            if next > 0 { lastAudible = next }
            playback.setMonitorLevel(Float(next))
        }
    }
}
