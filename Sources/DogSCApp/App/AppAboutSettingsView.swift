import AppKit
import SwiftUI

/// Icon, version, updates, feedback, source, support and the first-use guide.
struct AppAboutSettingsView: View {
    @ObservedObject private var updateController = AppUpdateController.shared
    @ObservedObject private var updateDialog = AppUpdateController.shared.updateDialog
    @ObservedObject private var guideAccess = FirstLaunchGuideAccess.shared
    @State private var showsSupportSheet = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 16) {
                DogMark(size: 68)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(AppIdentity.displayName)
                        .font(.appUI(size: 24, weight: .semibold))
                        .foregroundStyle(EditorTheme.primaryText)
                    Text(String(format: appLocalized("版本 %@"), updateController.currentVersionDescription))
                        .font(.appUI(size: 12.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(EditorTheme.secondaryText)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 12)
            }
            .padding(.vertical, 14)
            .padding(.bottom, 8)
            SettingsGroup {
                SettingsRow("自动检查更新") {
                    EditorToggle(isOn: Binding(
                        get: { updateController.automaticallyChecksForUpdates },
                        set: { updateController.setAutomaticallyChecksForUpdates($0) }
                    ))
                    .disabled(!updateController.isFormalRelease)
                    .accessibilityLabel(appLocalized("自动检查更新"))
                    .help(appLocalized(updateController.availabilityDescription))
                }
                SettingsRow("检查更新", detail: updateController.checkDetail, last: true) {
                    let hasUpdate = !updateDialog.page.title.isEmpty && updateDialog.page.stage != .checking
                    let action = hasUpdate ? "查看更新" : (updateController.isChecking ? "取消" : "立即检查")
                    Button(appLocalized(updateController.canPreview ? "预览更新弹窗" : action)) {
                        if updateController.canPreview { updateController.previewUpdate() }
                        else { updateController.checkForUpdates() }
                    }
                        .buttonStyle(.appSheet)
                        .disabled(!updateController.canPreview && !hasUpdate && !updateController.canCheckForUpdates && !updateController.isChecking)
                }
            }
            SettingsGroup {
                SettingsRow("反馈问题", detail: "在 GitHub 上提交") {
                    Button(appLocalized("打开")) { NSWorkspace.shared.open(AppProjectLinks.feedback) }
                        .buttonStyle(.appSheet)
                }
                SettingsRow("源代码", detail: "在 GitHub 上查看") {
                    Button(appLocalized("打开")) { NSWorkspace.shared.open(AppProjectLinks.source) }
                        .buttonStyle(.appSheet)
                }
                SettingsRow("首次使用引导", detail: "重新看一遍") {
                    Button(appLocalized("重新开始")) { WindowCoordinator.showFirstLaunchGuide() }
                        .buttonStyle(.appSheet)
                        .disabled(!guideAccess.isAvailable)
                        .accessibilityIdentifier("settings.first-launch-guide")
                }
                SettingsRow("请作者喝杯咖啡", last: true) {
                    Button { showsSupportSheet = true } label: {
                        HStack(spacing: 6) {
                            AppLineIcon(kind: .cup, size: 13)
                            Text(appLocalized("赞赏…"))
                        }
                    }
                    .buttonStyle(.appSheetGhost)
                    .accessibilityIdentifier("settings.about.support")
                }
            }
        }
        .sheet(isPresented: $showsSupportSheet) { AppSupportSheet() }
    }
}

private enum AppProjectLinks {
    static let source = URL(string: "https://github.com/laogou717/dogsc")!
    static let feedback = URL(string: "https://github.com/laogou717/dogsc/issues")!
}
