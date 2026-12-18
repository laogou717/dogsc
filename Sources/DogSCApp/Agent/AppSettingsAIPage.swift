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
        SettingsPageHeader(title: "AI", lead: "选择剪辑助手，管理登录和连接")
        SettingsGroup {
            SettingsRow("默认 AI", detail: "对话里也可以随时切换", last: chat.provider == nil) {
                SettingsMenu(chat.provider?.title ?? appLocalized("未选择")) {
                    ForEach(AgentChatModel.Provider.allCases) { candidate in
                        Button {
                            if chat.provider == nil { chat.connect(candidate) } else { chat.switchProvider(to: candidate) }
                        } label: {
                            if chat.provider == candidate {
                                EditorSymbolLabel(candidate.title, systemImage: "checkmark")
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
        SettingsGroup("本机助手", icon: .code) {
            ForEach(Self.cliProviders) { candidate in
                connectionRow(candidate)
            }
            SettingsRow("版本更新", detail: cliStatus.statusNotice ?? "检查已安装助手的版本", last: true) {
                Button {
                    cliStatus.refresh(forceLocal: true, checkRemote: true, userInitiated: true)
                    integrations.refresh()
                } label: {
                    if cliStatus.isCheckingUpdates {
                        ActivityRing(12)
                    } else {
                        Text(appLocalized("检查更新"))
                    }
                }
                .buttonStyle(.appSheet)
                .disabled(cliStatus.isCheckingUpdates)
            }
        }
        SettingsGroup("从其他应用编辑 DogSC", icon: .link) {
            ForEach(AgentIntegrations.Target.allCases) { target in
                integrationRow(target)
            }
            SettingsRow("其他 MCP 客户端", detail: "连接 Cursor 等工具时，请保持 DogSC 打开。", last: true) {
                Button(appLocalized(copiedConfig ? "已复制配置" : "复制 MCP 配置")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(AgentIntegrations.mcpConfigJSON, forType: .string)
                    copiedConfig = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copiedConfig = false }
                }
                .buttonStyle(.appSheetGhost)
                .fixedSize()
                Button(appLocalized(copiedInstructions ? "已复制说明" : "复制接入说明")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(AgentChatModel.installInstructions, forType: .string)
                    copiedInstructions = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copiedInstructions = false }
                }
                .buttonStyle(.appSheet)
                .fixedSize()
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
                        EditorSymbolLabel(model.name, systemImage: "checkmark")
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
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(detail)
                }
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                if case .running(let label, _) = actionState {
                    ActivityRing(12)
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
                    Button(appLocalized(isDownload ? "下载" : "安装")) {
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
                        Button(appLocalized("登录")) { chat.signIn(candidate) }.buttonStyle(.appSheet)
                    case .signingIn:
                        Button(appLocalized("检查登录")) { chat.refreshAccount(candidate) }.buttonStyle(.appSheet)
                    case .checking, .unknown:
                        ActivityRing()
                    }
                }
            }
            .fixedSize()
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
            return progress ?? appLocalized("完成后自动刷新版本号")
        }
        if case .completed(let message) = actionState {
            return message
        }
        if case .failed(let message, _) = actionState {
            return message
        }
        guard installed else {
            return switch candidate {
            case .codex: appLocalized("使用 ChatGPT 订阅或 OpenAI API")
            case .claude: appLocalized("使用 Claude 订阅，或通过环境变量设置 API 密钥")
            case .gemini: appLocalized("使用 Google 账号登录")
            }
        }
        var parts: [String] = []
        if let v = info.installedVersion {
            if info.verifiedUpToDate {
                parts.append(String(format: appLocalized("v%@ · 已是最新"), v))
            } else {
                parts.append("v\(v)")
            }
        }
        switch account {
        case .signedIn, .signedOut: break
        case .signingIn:
            parts.append(candidate == .codex ? appLocalized("在浏览器中完成登录") : appLocalized("在终端中完成登录"))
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
                ActivityRing()
            }
        }
        .help(appLocalized("在它自己的用户配置里添加名为 dogsc 的 MCP 服务器，并安装 dogsc-editor 技能；使用时 DogSC 需要保持打开。"))
    }
}
