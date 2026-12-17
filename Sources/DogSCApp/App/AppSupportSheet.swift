import AppKit
import SwiftUI

/// Both support entry points display the author's supplied image unchanged.
struct AppSupportSheet: View {
    @Environment(\.dismiss) private var dismiss

    private static let appreciationImage: NSImage? = Bundle.main.url(
        forResource: "AppreciationCode", withExtension: "jpg", subdirectory: "Support"
    ).flatMap { NSImage(contentsOf: $0) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                AppLineIcon(kind: .cup, size: 20)
                    .foregroundStyle(EditorTheme.focus)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(appLocalized("请我喝杯咖啡"))
                        .font(.appUI(size: 17, weight: .semibold))
                        .foregroundStyle(EditorTheme.primaryText)
                        .accessibilityAddTraits(.isHeader)
                    Text(appLocalized("免费开源 · 自愿支持"))
                        .font(.appUI(size: 12))
                        .foregroundStyle(EditorTheme.secondaryText)
                }
                Spacer()
                Button { dismiss() } label: { AppLineIcon(kind: .close, size: 16) }
                    .buttonStyle(.editorDismissIcon(size: 28))
                    .accessibilityLabel(appLocalized("关闭赞赏码"))
                    .help(appLocalized("关闭 (Esc)"))
            }

            if let image = Self.appreciationImage {
                Image(nsImage: image)
                    .resizable().interpolation(.high).scaledToFit()
                    .frame(width: 352, height: 352)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(EditorTheme.hairline, lineWidth: 0.5)
                    }
                    .accessibilityLabel(appLocalized("赞赏码"))
                    .accessibilityHint(appLocalized("使用手机扫描图片中的赞赏码"))
            } else {
                Text(appLocalized("赞赏码暂时无法显示"))
                    .foregroundStyle(EditorTheme.secondaryText)
                    .frame(width: 352, height: 352)
            }
        }
        .padding(20)
        .frame(width: 392)
        .background(EditorTheme.panelSurface)
        .appControlFocusAppearance()
        .onExitCommand { dismiss() }
    }
}
