import AppKit
import SwiftUI

/// Settings → AI: which local CLI the editor talks to (Codex, Claude Code,
/// Antigravity CLI), its model and effort, one-click CLI install / version
/// updates, and external MCP integrations.
struct AppSettingsAIPage: View {
    @ObservedObject private var chat = AgentChatModel.shared
    @ObservedObject private var integrations = AgentIntegrations.shared
    @ObservedObject private var cliStatus = AgentCLIStatusStore.shared
    @State private var copiedInstructions = false
    @State private var copiedConfig = false

    private static let cliProviders: [AgentChatModel.Provider] = [.codex, .claude, .gemini]

    var body: some View {
        SettingsPageHeader(title: "AI", lead: "AI 剪辑、字幕和动效用哪一家")
        SettingsGroup {
            SettingsRow("默认 AI", detail: "对话里也可以随时切换", last: chat.provider == nil) {
                SettingsMenu(chat.provider?.title ?? appLocalized("未选择")) {
                    ForEach(AgentChatModel.Provider.allCases) { candidate in
                        Button {
                            if chat.provider == nil { chat.connect(candidate) } else { chat.switchProvider(to: candidate) }
                        } label: {
                            if chat.provider == candidate {
                                Label(candidate.title, systemImage: "checkmark")
                            } else {
                                Text(candidate.title)
                            }
                        }
                        .disabled(!chat.isAvailable(candidate))
                    }
                }
                .disabled(chat.isRunning)
                .accessibilityLabel(appLocalized("默认 AI"))
            }
            if chat.provider != nil {
                SettingsRow("模型", last: efforts.isEmpty) { modelMenu }
                if !efforts.isEmpty {
                    SettingsRow("思考强度", detail: "越高越慢、越仔细", last: true) {
                        AppSegmentedChoice(
                            options: efforts,
                            selection: Binding(
                                get: { currentEffort },
                                set: { chat.setCLIEffort($0) }
                            ),
                            label: { AgentChatModel.effortName($0) },
                            optionMinWidth: 52
                        )
                    }
                }
            }
        }
        SettingsGroup("本地 CLI 与版本", icon: .code) {
            ForEach(Self.cliProviders) { candidate in
                connectionRow(candidate)
            }
            SettingsRow("版本更新", detail: cliStatus.statusNotice ?? "自动检测新版本，支持在应用内直接安装与更新", last: true) {
                Button {
                    cliStatus.refresh(forceLocal: true, checkRemote: true, userInitiated: true)
                    integrations.refresh()
                } label: {
                    if cliStatus.isCheckingUpdates {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text(appLocalized("检查更新"))
                    }
                }
                .buttonStyle(.appSheet)
                .disabled(cliStatus.isCheckingUpdates)
            }
        }
        SettingsGroup("在其他 AI 里编辑 DogSC", icon: .link) {
            ForEach(AgentIntegrations.Target.allCases) { target in
                integrationRow(target)
            }
            SettingsRow("其他 MCP 客户端", detail: "适用于 Cursor、Windsurf 等；编辑时需保持 DogSC 打开", last: true) {
                Button(appLocalized(copiedConfig ? "已复制配置" : "复制 MCP 配置")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(AgentIntegrations.mcpConfigJSON, forType: .string)
                    copiedConfig = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copiedConfig = false }
                }
                .buttonStyle(.appSheetGhost)
                Button(appLocalized(copiedInstructions ? "已复制说明" : "复制安装提示词")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(AgentChatModel.installInstructions, forType: .string)
                    copiedInstructions = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copiedInstructions = false }
                }
                .buttonStyle(.appSheet)
            }
        }
        .onAppear {
            cliStatus.refresh(forceLocal: false, checkRemote: false)
            integrations.refresh()
            refreshAccounts(onlyUnknown: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            cliStatus.refresh(forceLocal: true, checkRemote: false)
            integrations.refresh()
            for candidate in Self.cliProviders {
                let account = chat.account(for: candidate)
                if account == .signingIn || (chat.isAvailable(candidate) && account == .unknown) {
                    chat.refreshAccount(candidate)
                }
            }
        }
    }

    private func refreshAccounts(onlyUnknown: Bool) {
        for candidate in Self.cliProviders {
            guard chat.isAvailable(candidate) else { continue }
            if !onlyUnknown || chat.account(for: candidate) == .unknown {
                chat.refreshAccount(candidate)
            }
        }
    }

    // MARK: Model

    private var modelMenu: some View {
        SettingsMenu(chat.selectedCLIModel.map { model in
            chat.effortLabel.isEmpty ? model.name : "\(model.name) · \(chat.effortLabel)"
        } ?? appLocalized("默认模型")) {
            ForEach(chat.cliModels) { model in
                Button {
                    chat.selectCLIModel(model)
                } label: {
                    if chat.selectedCLIModel?.slug == model.slug {
                        Label(model.name, systemImage: "checkmark")
                    } else {
                        Text(model.name)
                    }
                }
            }
        }
        .disabled(chat.cliModels.isEmpty)
        .onAppear {
            if chat.provider == .codex, chat.codexModels.isEmpty { chat.loadCodexModels() }
        }
    }

    private var efforts: [String] {
        chat.selectedCLIModel?.efforts ?? []
    }

    private var currentEffort: String {
        let effort = chat.cliEffort
        return efforts.contains(effort) ? effort : (chat.selectedCLIModel?.defaultEffort ?? "")
    }

    // MARK: Connections

    private func connectionRow(_ candidate: AgentChatModel.Provider) -> some View {
        let executable = candidate.executable
        let info = cliStatus.info(for: executable)
        let actionState = cliStatus.actionState(for: executable)
        let installed = info.isInstalled || chat.isAvailable(candidate)
        let account = chat.account(for: candidate)
        let isCurrent = chat.provider == candidate
        let detail = connectionDetail(candidate, installed: installed, info: info, account: account, actionState: actionState)
        return HStack(spacing: 12) {
            AgentProviderLogo(provider: candidate, size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(candidate.title)
                    .font(.appUI(size: 14, weight: .medium))
                    .foregroundStyle(EditorTheme.primaryText)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.appUI(size: 12.5))
                        .foregroundStyle(detailColor(for: actionState))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                if case .running(let label, _) = actionState {
                    ProgressView().controlSize(.mini)
                    Text(label)
                        .font(.appUI(size: 12))
                        .foregroundStyle(EditorTheme.secondaryText)
                } else if case .failed(_, let command) = actionState {
                    Button(appLocalized("复制命令")) {
                        cliStatus.copyCommand(command)
                    }
                    .buttonStyle(.appSheetGhost)
                    Button(appLocalized("重试")) {
                        if installed { cliStatus.update(executable) } else { cliStatus.install(executable) }
                    }
                    .buttonStyle(.appSheet)
                } else if !installed {
                    SettingsStatusPill(text: "未安装", kind: .later)
                    let isDownload: Bool = {
                        if case .openURL = AgentCLI.installPlan(for: executable) { return true }
                        return false
                    }()
                    Button(appLocalized(isDownload ? "前往下载" : "一键安装")) {
                        cliStatus.install(executable)
                    }
                    .buttonStyle(.appSheet)
                } else {
                    if info.hasUpdate, let latest = info.latestVersion {
                        Button(String(format: appLocalized("更新 v%@"), latest)) {
                            cliStatus.update(executable)
                        }
                        .buttonStyle(.appSheet)
                    } else if executable == "agy", !info.verifiedUpToDate {
                        Button(appLocalized("检查更新")) {
                            cliStatus.update(executable)
                        }
                        .buttonStyle(.appSheetGhost)
                        .help(appLocalized("在应用内运行 agy update，有新版本时自动更新"))
                    }
                    switch account {
                    case .signedIn:
                        SettingsStatusPill(text: isCurrent ? "当前使用" : "已就绪", kind: .ok)
                    case .signedOut:
                        SettingsStatusPill(text: "未登录", kind: .missing)
                        Button(appLocalized("登录")) { chat.signIn(candidate) }.buttonStyle(.appSheet)
                    case .signingIn:
                        Button(appLocalized("已登录")) { chat.refreshAccount(candidate) }.buttonStyle(.appSheet)
                    case .checking, .unknown:
                        ProgressView().controlSize(.small)
                    }
                }
            }
        }
        .padding(.vertical, 8)
        .frame(minHeight: 52)
        .overlay(alignment: .bottom) {
            Rectangle().fill(EditorTheme.chrome(0.075)).frame(height: 1)
        }
        .accessibilityElement(children: .contain)
    }

    private func detailColor(for state: AgentCLIStatusStore.ActionState) -> Color {
        switch state {
        case .failed: return EditorTheme.destructiveText
        case .completed: return EditorTheme.success
        case .idle, .running: return EditorTheme.tertiaryText
        }
    }

    private func connectionDetail(_ candidate: AgentChatModel.Provider, installed: Bool,
                                  info: AgentCLIStatusStore.Info, account: AgentChatModel.CodexAccount,
                                  actionState: AgentCLIStatusStore.ActionState) -> String? {
        if case .running(_, let progress) = actionState {
            return progress ?? appLocalized("正在应用内后台执行，完成后自动刷新版本号…")
        }
        if case .completed(let message) = actionState {
            return message
        }
        if case .failed(let message, _) = actionState {
            return message
        }
        guard installed else {
            return switch candidate {
            case .codex: appLocalized("支持 ChatGPT 订阅账号或 OpenAI API")
            case .claude: appLocalized("支持 Claude 订阅账号，也可通过环境变量接入自定义 API Key")
            case .gemini: appLocalized("使用本机 Antigravity CLI 与 Google 账号")
            }
        }
        var parts: [String] = []
        if let v = info.installedVersion {
            if info.hasUpdate, let latest = info.latestVersion {
                parts.append("v\(v) → v\(latest)")
            } else if info.verifiedUpToDate {
                parts.append(String(format: appLocalized("v%@ · 已是最新"), v))
            } else {
                parts.append("v\(v)")
            }
        }
        switch account {
        case .signedIn: parts.append(appLocalized("已登录"))
        case .signedOut: parts.append(appLocalized("登录后即可使用"))
        case .signingIn: parts.append(appLocalized("完成登录后点“已登录”"))
        case .checking, .unknown: parts.append(appLocalized("检查中…"))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: Other AIs

    private func integrationRow(_ target: AgentIntegrations.Target) -> some View {
        let state = integrations.state(target)
        let detail: String? = switch state {
        case .notInstalled: nil
        case .disconnected: "连接后，在它里面就能直接编辑打开的项目"
        case .outdated: "连接信息过期了，点“更新”"
        case .connected: target.skillFolder == nil ? "已添加 DogSC 工具，使用说明随工具一起提供" : "已添加 DogSC 工具和技能"
        case .working: "正在处理…"
        case .failed(let message): message
        }
        return SettingsRow(target.title, detail: detail) {
            switch state {
            case .notInstalled:
                SettingsStatusPill(text: "未安装", kind: .later)
            case .disconnected, .failed:
                Button(appLocalized("连接")) { integrations.connect(target) }.buttonStyle(.appSheet)
            case .outdated:
                Button(appLocalized("更新")) { integrations.connect(target) }.buttonStyle(.appSheet)
            case .connected:
                SettingsStatusPill(text: "已连接", kind: .ok)
                Button(appLocalized("移除")) { integrations.disconnect(target) }.buttonStyle(.appSheet)
            case .working:
                ProgressView().controlSize(.small)
            }
        }
        .help(appLocalized("在它自己的用户配置里添加名为 dogsc 的 MCP 服务器，并安装 dogsc-editor 技能；使用时 DogSC 需要保持打开。"))
    }
}
