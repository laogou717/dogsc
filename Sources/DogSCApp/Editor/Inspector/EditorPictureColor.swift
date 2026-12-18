import RecorderCore
import SwiftUI

extension EditorInspectorView {
    var pictureColorSection: some View {
        let value = canvasBinding(\.pictureColor, actionName: "调整画面色彩")
        let look = Binding<PictureColor.Look>(
            get: { value.wrappedValue.look },
            set: { next in
                guard next != value.wrappedValue.look else { return }
                value.wrappedValue.look = next
            }
        )
        let title: (PictureColor.Look) -> String = { choice in
            switch choice {
            case .natural: "原色"
            case .vivid: "鲜明"
            case .monochrome: "黑白"
            }
        }
        return EditorInspectorSection("画面色彩", icon: .halfCircle, collapsedDetail: appLocalized(title(look.wrappedValue))) {
            EditorSegmentedControl(
                options: PictureColor.Look.allCases,
                title: title,
                selection: look
            )
            .accessibilityIdentifier("editor.picture.look")
            if look.wrappedValue != .monochrome {
                sliderRow("饱和度", value: canvasBinding(\.pictureColor.saturation, actionName: "调整饱和度"),
                          range: 0...1.8, interactionScope: .canvas, format: .percent, showsCanvasValue: true)
            }
            if !value.wrappedValue.isNeutral {
                Button { value.wrappedValue = PictureColor() } label: {
                    HStack(spacing: 5) {
                        AppLineIcon(kind: .refresh, size: 13)
                        Text(appLocalized("恢复原色")).font(.appUI(size: 12, weight: .medium))
                    }
                    .foregroundStyle(EditorTheme.bodyText)
                    .padding(.horizontal, 5)
                    .frame(height: 24)
                }
                .buttonStyle(.editorToolbarPress)
                .accessibilityIdentifier("editor.picture.reset")
                .transition(.opacity)
            }
        }
        .animation(SpringMotion.wash, value: value.wrappedValue.isNeutral)
    }
}
