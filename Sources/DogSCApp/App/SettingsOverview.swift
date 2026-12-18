import SwiftUI

/// Shortcuts and detail pages share the recorder and timeline preferences.
/// Only the rows scroll on a short display. Navigation stays within reach.
struct SettingsOverview: View {
    @Binding var previewResolution: EditorPreviewResolutionMode
    @Binding var opensEditor: Bool
    @Binding var snapping: Bool
    let missingPermissions: Bool
    let open: (AppSettingsSection) -> Void
    let close: () -> Void

    @AppStorage(AppPreferences.editorTimelineHoverPreviewEnabledKey) private var skimming = false
    @ObservedObject private var guide = FirstLaunchGuideAccess.shared

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { viewport in
                let compact = viewport.size.height < 274
                let spacing = compact ? min(12, max(7, (viewport.size.height - 176) / 6))
                                      : min(15, max(8, (viewport.size.height - 239) / 6))
                AppKeyboardFocusScrollView {
                    VStack(spacing: spacing) {
                        identity(compact: compact)
                        rule
                        row("倒计时") {
                            CountdownChoice(optionMinWidth: 71)
                        }
                        row("预览画质", detail: "只影响预览，导出画质不变。", compact: compact) {
                            AppSegmentedChoice(options: [.low, .full], selection: $previewResolution,
                                               label: { $0.label }, optionMinWidth: 81)
                        }
                        row("录完直接进入剪辑台") { EditorToggle(isOn: $opensEditor) }
                        row("时间线吸附", detail: "拖动时吸附到播放头和片段边缘", compact: compact) {
                            EditorToggle(isOn: $snapping)
                        }
                        row("悬停扫视", detail: "鼠标经过片段时临时预览对应画面。", compact: compact) {
                            EditorToggle(isOn: $skimming)
                        }
                    }
                    .padding(.top, compact ? 9 : min(19, spacing + 4))
                    .padding(.bottom, compact ? 9 : min(14, spacing))
                    .padding(.horizontal, 23)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            footer.padding(.horizontal, 23)
        }
        .frame(maxWidth: 710, maxHeight: 472)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var rule: some View {
        Rectangle().fill(EditorTheme.chrome(0.10)).frame(height: 0.5)
    }

    private func identity(compact: Bool) -> some View {
        HStack(spacing: 12) {
            DogMark(size: compact ? 40 : 46)
            VStack(alignment: .leading, spacing: 4) {
                Text(AppIdentity.displayName)
                    .font(.appUI(size: 17, weight: .semibold))
                    .foregroundStyle(EditorTheme.primaryText)
                Text(String(format: appLocalized("版本 %@"), AppUpdateController.shared.currentVersionDescription))
                    .font(.appUI(size: 12))
                    .foregroundStyle(EditorTheme.secondaryText)
            }
            Spacer(minLength: 0)
            Button { WindowCoordinator.replayOpening() } label: {
                HStack(spacing: 6) {
                    AppLineIcon(kind: .replay, size: 16)
                    Text(appLocalized("重播开场"))
                }
            }
            .buttonStyle(.appSheet)
            .disabled(!guide.isAvailable)
            .help(appLocalized(guide.isAvailable ? "重播开场" : "请先结束录制再重播开场。"))
            .accessibilityIdentifier("settings.replay-intro")
        }
    }

    private func row<Control: View>(_ title: String, detail: String? = nil, compact: Bool = false,
                                    @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(appLocalized(title))
                    .font(.appUI(size: 13, weight: .semibold))
                    .foregroundStyle(EditorTheme.bodyText)
                if let detail, !compact {
                    Text(appLocalized(detail))
                        .font(.appUI(size: 11.5))
                        .foregroundStyle(EditorTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            control().fixedSize().accessibilityLabel(appLocalized(title))
                .accessibilityHint(detail.map { appLocalized($0) } ?? "")
        }
        .help(detail.map { appLocalized($0) } ?? appLocalized(title))
    }

    private var footer: some View {
        VStack(spacing: 0) {
            rule
            ViewThatFits(in: .horizontal) {
                actions(icons: true)
                actions(icons: false)
            }
            .padding(.top, 15)
            HStack(spacing: 0) {
                ForEach(AppSettingsSection.more) { section in
                    if section != .general {
                        Rectangle().fill(EditorTheme.chrome(0.13)).frame(width: 0.5, height: 11)
                            .padding(.horizontal, 4)
                    }
                    Button { open(section) } label: {
                        HStack(spacing: 4) {
                            Text(section == .about ? appLocalized("关于") : section.label)
                            if section == .permissions && missingPermissions {
                                Circle().fill(EditorTheme.accent).frame(width: 5, height: 5)
                            }
                        }
                        .font(.appUI(size: 12, weight: .medium))
                        .padding(.horizontal, 6)
                        .frame(minHeight: 26).contentShape(Rectangle())
                    }
                    .buttonStyle(EditorToolbarPressButtonStyle())
                    .help(section.label)
                    .accessibilityIdentifier("settings.section.\(section.rawValue)")
                }
                Spacer(minLength: 10)
                Text(appLocalized("设置自动保存")).font(.appUI(size: 11.5))
            }
            .foregroundStyle(EditorTheme.secondaryText)
            .padding(.leading, -6)
            .padding(.top, 9)
            .padding(.bottom, 14)
        }
    }

    private func actions(icons: Bool) -> some View {
        HStack(spacing: 8) {
            ForEach(AppSettingsSection.shortcutsBar) { section in
                Button { open(section) } label: {
                    HStack(spacing: 6) {
                        if icons { AppLineIcon(kind: section.icon, size: 16) }
                        Text(section.label)
                    }
                }
                .buttonStyle(.appSheet)
                .accessibilityIdentifier("settings.section.\(section.rawValue)")
            }
            Spacer(minLength: 4)
            Button(action: close) {
                HStack(spacing: 6) {
                    if icons { AppLineIcon(kind: .check, size: 17) }
                    Text(appLocalized("完成"))
                }
            }
            .buttonStyle(.appSheetPrimary)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("settings.done")
        }
        .lineLimit(1)
    }
}
