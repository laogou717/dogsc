import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// EDT-054: the AI page of the library. Before a provider is connected it is
/// a short setup; afterwards the setup folds away and the page is only a
/// conversation, with the composer pinned to the bottom.
struct EditorAIInspector: View {
    @ObservedObject private var chat = AgentChatModel.shared

    var body: some View {
        let setup = chat.provider == nil
        AppPageSwap(id: setup, from: setup ? .leading : .trailing) {
            if setup {
                AgentSetupView(chat: chat)
            } else {
                AgentConversationView(chat: chat)
            }
        }
    }
}

// MARK: - Brand Logos

/// Crisp pure-vector brand marks for the three built-in coding CLIs.
struct AgentProviderLogo: View {
    let provider: AgentChatModel.Provider
    var size: CGFloat = 28

    var body: some View {
        let iconSize = size * 0.56
        Group {
            switch provider {
            case .codex:
                CodexKnotShape()
                    .stroke(EditorTheme.primaryText, style: StrokeStyle(lineWidth: max(1.2, size * 0.052), lineCap: .round, lineJoin: .round))
                    .frame(width: iconSize, height: iconSize)
            case .claude:
                ClaudeStarburstShape()
                    .fill(EditorTheme.primaryText)
                    .frame(width: iconSize, height: iconSize)
            case .gemini:
                AntigravityMarkShape()
                    .stroke(EditorTheme.primaryText, style: StrokeStyle(lineWidth: max(1.35, size * 0.062), lineCap: .round, lineJoin: .round))
                    .frame(width: iconSize, height: iconSize)
            }
        }
        .frame(width: size, height: size)
        .background(
            RoundedRectangle(cornerRadius: max(6, size * 0.25), style: .continuous)
                .fill(EditorTheme.chrome(0.065))
        )
        .accessibilityHidden(true)
    }
}

/// Six-petal geometric knot inspired by OpenAI / Codex.
private struct CodexKnotShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let cx = rect.midX, cy = rect.midY
        let r = min(rect.width, rect.height) * 0.44
        let inner = r * 0.42
        let loopW = r * 0.52
        for i in 0..<6 {
            let a = CGFloat(i) * (.pi / 3) - .pi / 2
            let aNext = a + .pi / 3
            let p0 = CGPoint(x: cx + cos(a) * inner, y: cy + sin(a) * inner)
            let p1 = CGPoint(x: cx + cos(a) * r + cos(a + .pi / 2) * loopW * 0.38,
                             y: cy + sin(a) * r + sin(a + .pi / 2) * loopW * 0.38)
            let p2 = CGPoint(x: cx + cos(aNext) * r - cos(aNext + .pi / 2) * loopW * 0.38,
                             y: cy + sin(aNext) * r - sin(aNext + .pi / 2) * loopW * 0.38)
            let p3 = CGPoint(x: cx + cos(aNext) * inner, y: cy + sin(aNext) * inner)
            path.move(to: p0)
            path.addCurve(to: p3, control1: p1, control2: p2)
        }
        return path
    }
}

/// Ten-ray starburst inspired by Claude.
private struct ClaudeStarburstShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let cx = rect.midX, cy = rect.midY
        let outer = min(rect.width, rect.height) * 0.49
        let inner = outer * 0.24
        let rays = 10
        let halfStep = .pi / CGFloat(rays)
        for i in 0..<rays {
            let a = CGFloat(i) * (2 * .pi / CGFloat(rays)) - .pi / 2
            let tip = i.isMultiple(of: 2) ? outer : outer * 0.82
            let tipPt = CGPoint(x: cx + cos(a) * tip, y: cy + sin(a) * tip)
            let valleyPt = CGPoint(x: cx + cos(a + halfStep) * inner, y: cy + sin(a + halfStep) * inner)
            if i == 0 {
                path.move(to: tipPt)
            } else {
                path.addLine(to: tipPt)
            }
            path.addLine(to: valleyPt)
        }
        path.closeSubpath()
        return path
    }
}

/// Ascending delta arch with orbital horizon inspired by Google Antigravity.
private struct AntigravityMarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let w = rect.width, h = rect.height
        // Rising A-arch
        path.move(to: CGPoint(x: rect.minX + w * 0.14, y: rect.maxY - h * 0.14))
        path.addQuadCurve(
            to: CGPoint(x: rect.midX, y: rect.minY + h * 0.12),
            control: CGPoint(x: rect.minX + w * 0.34, y: rect.minY + h * 0.30)
        )
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX - w * 0.14, y: rect.maxY - h * 0.14),
            control: CGPoint(x: rect.maxX - w * 0.34, y: rect.minY + h * 0.30)
        )
        // Curved orbital crossbar
        path.move(to: CGPoint(x: rect.minX + w * 0.24, y: rect.maxY - h * 0.34))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX - w * 0.24, y: rect.maxY - h * 0.34),
            control: CGPoint(x: rect.midX, y: rect.maxY - h * 0.48)
        )
        return path
    }
}

// MARK: - Setup

private struct AgentSetupView: View {
    @ObservedObject var chat: AgentChatModel
    @ObservedObject private var cliStatus = AgentCLIStatusStore.shared
    @State private var copiedPrompt = false

    private static let providers: [AgentChatModel.Provider] = [.codex, .claude, .gemini]

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    AppLineIcon(kind: .sparkle, size: 22)
                        .foregroundStyle(EditorTheme.accent)
                        .padding(.bottom, 5)
                    Text(appLocalized("连接剪辑助手"))
                        .font(EditorTypography.pageTitle)
                        .foregroundStyle(EditorTheme.primaryText)
                    Text(appLocalized("选择本机助手，剪辑、加字幕或做动效。"))
                        .font(EditorTypography.helper)
                        .foregroundStyle(EditorTheme.secondaryText)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)

                VStack(spacing: 0) {
                    ForEach(Array(Self.providers.enumerated()), id: \.element.id) { index, candidate in
                        cliRow(candidate)
                        if index < Self.providers.count - 1 {
                            Rectangle().fill(EditorTheme.hairline).frame(height: 1).padding(.leading, 38)
                        }
                    }
                }

                if let notice = cliStatus.statusNotice {
                    Text(notice)
                        .font(.appUI(size: 11.5))
                        .foregroundStyle(EditorTheme.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text(appLocalized("从其他应用编辑 DogSC"))
                        .font(.appUI(size: 11.5, weight: .medium))
                        .foregroundStyle(EditorTheme.tertiaryText)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(AgentChatModel.installInstructions, forType: .string)
                        withAnimation(SpringMotion.fade) { copiedPrompt = true }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { withAnimation(SpringMotion.fade) { copiedPrompt = false } }
                    } label: {
                        HStack(spacing: 5) {
                            AppLineIcon(kind: copiedPrompt ? .check : .duplicate, size: 13)
                            Text(appLocalized(copiedPrompt ? "已复制说明" : "复制接入说明"))
                        }
                        .font(.appUI(size: 11.5))
                        .foregroundStyle(EditorTheme.secondaryText)
                        .padding(.horizontal, 10).frame(height: 28)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(EditorTheme.groupSurface))
                    }
                    .buttonStyle(AIPressStyle(radius: 7))
                    .help(appLocalized("把说明发给支持 MCP 的助手，连接当前剪辑台。"))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
        }
        .scrollIndicators(.never)
        .onAppear {
            cliStatus.refresh(forceLocal: false, checkRemote: false)
            for candidate in Self.providers where chat.isAvailable(candidate) && chat.account(for: candidate) == .unknown {
                chat.refreshAccount(candidate)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            cliStatus.refresh(forceLocal: true, checkRemote: false)
            for candidate in Self.providers where chat.isAvailable(candidate) {
                let account = chat.account(for: candidate)
                if account == .signingIn || account == .unknown {
                    chat.refreshAccount(candidate)
                }
            }
        }
    }

    private func pill(_ title: String, filled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.appUI(size: 11, weight: .semibold))
                .foregroundStyle(filled ? EditorTheme.onAccentFill : EditorTheme.secondaryText)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(filled ? EditorTheme.accent : EditorTheme.chrome(0.07)))
        }
        .buttonStyle(AIPressStyle(radius: 7))
    }

    /// Updates are secondary to sign-in. Keep actions together and let them
    /// move to the next line before they can squeeze the provider name.
    private func cliRow(_ candidate: AgentChatModel.Provider) -> some View {
        let executable = candidate.executable
        let info = cliStatus.info(for: executable)
        let state = cliStatus.actionState(for: executable)
        let installed = info.isInstalled || chat.isAvailable(candidate)
        let account = chat.account(for: candidate)
        let status = cliStatusText(candidate, installed: installed, account: account, actionState: state)
        let version = info.installedVersion.map { value in
            Text("v\(value)")
                .font(.appUI(size: 10.5).monospacedDigit())
                .foregroundStyle(EditorTheme.tertiaryText)
                .lineLimit(1)
                .truncationMode(.middle)
                .help("v\(value)")
        }
        let compactStatus: Bool
        if case .idle = state {
            compactStatus = account == .signedIn || account == .signedOut
        } else {
            compactStatus = false
        }
        let details = VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(candidate.title)
                    .font(.appUI(size: 13, weight: .semibold))
                    .foregroundStyle(EditorTheme.primaryText)
                    .lineLimit(1)
                    .layoutPriority(1)
                if !compactStatus { version }
            }
            HStack(spacing: 5) {
                Circle()
                    .fill(cliDotColor(installed: installed, account: account, actionState: state))
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(status)
                    .font(EditorTypography.helper)
                    .foregroundStyle(EditorTheme.secondaryText)
                    .lineLimit(2)
                    .layoutPriority(1)
                    .help(status)
                if compactStatus { version }
            }
        }
        let controls = HStack(spacing: 6) {
            cliActionButtons(candidate, installed: installed, info: info, account: account, actionState: state)
        }.fixedSize()
        return HStack(alignment: .top, spacing: 10) {
            AgentProviderLogo(provider: candidate, size: 28).padding(.top, 1)
            VStack(alignment: .leading, spacing: 7) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 0) {
                        details.fixedSize()
                        Spacer(minLength: 8)
                        controls
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        details
                        controls
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if case .failed(let message, let command) = state {
                    Text(message)
                        .font(EditorTypography.helper)
                        .foregroundStyle(EditorTheme.destructiveText)
                        .lineLimit(3)
                        .help(message)
                    Button(appLocalized("复制命令")) { cliStatus.copyCommand(command) }
                        .buttonStyle(.plain)
                        .font(.appUI(size: 11, weight: .medium))
                        .foregroundStyle(EditorTheme.focus)
                }
            }
        }
        .padding(.vertical, 11)
        .accessibilityElement(children: .contain)
        .onAppear { if installed, account == .unknown { chat.refreshAccount(candidate) } }
    }

    @ViewBuilder
    private func cliActionButtons(_ candidate: AgentChatModel.Provider, installed: Bool,
                                  info: AgentCLIStatusStore.Info, account: AgentChatModel.CodexAccount,
                                  actionState: AgentCLIStatusStore.ActionState) -> some View {
        let executable = candidate.executable
        if case .running(let label, _) = actionState {
            HStack(spacing: 5) {
                ActivityRing(12)
                Text(label)
                    .font(.appUI(size: 11, weight: .medium))
                    .foregroundStyle(EditorTheme.secondaryText)
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(EditorTheme.chrome(0.06)))
        } else if !installed {
            let isDownload: Bool = {
                if case .openURL = AgentCLI.installPlan(for: executable) { return true }
                return false
            }()
            pill(appLocalized(isDownload ? "下载" : "安装"), filled: false) {
                cliStatus.install(executable)
            }
        } else {
            if info.hasUpdate, let latest = info.latestVersion {
                pill(appLocalized("更新"), filled: false) {
                    cliStatus.update(executable)
                }
                .help(String(format: appLocalized("更新 v%@"), latest))
            }
            switch account {
            case .signedIn: pill(appLocalized("使用")) { chat.connect(candidate) }
            case .signedOut: pill(appLocalized("登录"), filled: false) { chat.signIn(candidate) }
            case .signingIn: pill(appLocalized("检查登录")) { chat.refreshAccount(candidate) }
            case .checking, .unknown: ActivityRing()
            }
        }
    }

    private func cliDotColor(installed: Bool, account: AgentChatModel.CodexAccount,
                             actionState: AgentCLIStatusStore.ActionState) -> Color {
        if case .failed = actionState { return EditorTheme.destructiveText }
        if actionState.isRunning { return EditorTheme.accent }
        guard installed else { return EditorTheme.tertiaryText.opacity(0.45) }
        switch account {
        case .signedIn: return EditorTheme.success
        case .signedOut, .signingIn, .checking, .unknown: return EditorTheme.tertiaryText
        }
    }

    private func cliStatusText(_ candidate: AgentChatModel.Provider, installed: Bool,
                               account: AgentChatModel.CodexAccount,
                               actionState: AgentCLIStatusStore.ActionState) -> String {
        if case .running(_, let progress) = actionState {
            return progress ?? appLocalized("完成后自动刷新")
        }
        if case .completed(let message) = actionState {
            return message
        }
        if case .failed = actionState {
            return appLocalized("执行失败")
        }
        guard installed else { return appLocalized("未安装") }
        switch account {
        case .signedIn: return appLocalized("已就绪")
        case .signedOut: return appLocalized("未登录")
        case .signingIn: return candidate == .codex ? appLocalized("在浏览器中完成登录") : appLocalized("在终端中完成登录")
        case .checking, .unknown: return appLocalized("正在检查登录状态…")
        }
    }
}

// MARK: - Conversation

/// EDT-064: the conversation, Claude-style. The user's words sit in a light
/// bubble on the right; the assistant writes formatted Markdown prose. Each
/// turn's edits form one step list, and a finished turn ends in a result card
/// that says what changed and can play it or put it all back.
private struct AgentConversationView: View {
    @ObservedObject var chat: AgentChatModel
    @State private var showsModelSettings = false
    @State private var showsHistory = false

    var body: some View {
        VStack(spacing: 0) {
            threadHeader
            if chat.messages.isEmpty && !chat.isRunning {
                AssistantStartingPoints(context: chat.projectContext) { title, prepareSpeech in
                    chat.send(title, prepareSpeech: prepareSpeech)
                }
            } else {
                // Never reuse a long thread's lazy layout for a short or cleared
                // conversation. Keep the composer and its focus outside this boundary.
                Transcript(chat: chat, showsModelSettings: $showsModelSettings)
                    .id(chat.transcriptID)
            }
            AgentComposerView(chat: chat, showsModelSettings: $showsModelSettings)
        }
        // History drops down from the header inside the panel, like a menu.
        .overlay(alignment: .topTrailing) {
            if showsHistory {
                ZStack(alignment: .topTrailing) {
                    Color.black.opacity(0.001)
                        .onTapGesture { withAnimation(SpringMotion.panel) { showsHistory = false } }
                    ThreadHistoryPopover(chat: chat) {
                        withAnimation(SpringMotion.panel) { showsHistory = false }
                    }
                    .padding(.top, 40).padding(.horizontal, 8)
                    .transition(.opacity.combined(with: .offset(y: -6)))
                }
                .focusable(false)
                .onExitCommand { withAnimation(SpringMotion.panel) { showsHistory = false } }
            }
        }
    }

    private struct Transcript: View {
        @ObservedObject var chat: AgentChatModel
        @Binding var showsModelSettings: Bool
        @State private var followsLatest = true
        @State private var hasNewOutput = false
        @State private var viewportHeight: CGFloat = 0
        @State private var followLatestUpdate = EditorMainAction()
        @State private var scrollFollow = AIConversationFollowState()

        var body: some View {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(chat.messages) { message in
                            MessageRow(
                                chat: chat,
                                message: message,
                                isRunning: chat.isRunning,
                                isStreaming: chat.streamingMessageID == message.id,
                                canRevert: message.role == .result ? chat.canRevert(message) : false,
                                provider: chat.provider,
                                switchableProviders: message.role == .error ? chat.switchableProviders : [],
                                onDismiss: { chat.dismiss(message.id) }
                            ) { action in
                                switch action {
                                case .signIn: if let provider = chat.provider { chat.signIn(provider) }
                                case .chooseModel, .switchProvider: showsModelSettings = true
                                }
                            }
                            .equatable()
                            .id(message.id)
                        }
                        if chat.isRunning {
                            HStack(alignment: .top, spacing: 7) {
                                if chat.streamingMessageID == nil { DogMark(size: 18) }
                                LiveActivityRow(activity: chat.activity, startedAt: chat.turnStartedAt)
                            }.id("working")
                        }
                        Color.clear.frame(height: 1).id("ai-bottom")
                    }
                    .onGeometryChange(for: AIConversationScrollMetrics.self) { geometry in
                        AIConversationScrollMetrics(
                            originY: geometry.frame(in: .named("ai-scroll")).minY,
                            height: geometry.size.height
                        )
                    } action: { metrics in
                        let decision = scrollFollow.observe(metrics, viewportHeight: viewportHeight, following: followsLatest)
                        switch decision {
                        case .atBottom:
                            if !followsLatest { followsLatest = true }
                            if hasNewOutput { hasNewOutput = false }
                        case .readingHistory:
                            if followsLatest { followsLatest = false }
                            followLatestUpdate.cancel()
                        case .follow:
                            scrollToLatest(using: proxy)
                        case .none: break
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 6)
                    .padding(.bottom, 16)
                }
                .scrollIndicators(.never)
                .coordinateSpace(name: "ai-scroll")
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewportHeight = $0 }
                .overlay(alignment: .bottom) {
                    if hasNewOutput {
                        Button {
                            followsLatest = true
                            hasNewOutput = false
                            withAnimation(SpringMotion.wash) { proxy.scrollTo("ai-bottom", anchor: .bottom) }
                        } label: {
                            HStack(spacing: 5) {
                                Text(appLocalized("有新进展"))
                                EditorSymbol("arrow.down", size: 10)
                            }
                            .font(.appUI(size: 12))
                            .foregroundStyle(EditorTheme.accent)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(EditorTheme.panelRaised, in: Capsule())
                            .overlay(Capsule().strokeBorder(EditorTheme.hairline, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, 8)
                    }
                }
                .onDisappear { followLatestUpdate.cancel() }
                .onChange(of: chat.messagesRevision, initial: true) { _, _ in
                    guard followsLatest else { hasNewOutput = true; return }
                    scrollToLatest(using: proxy)
                }
            }
        }

        private func scrollToLatest(using proxy: ScrollViewProxy) {
            followLatestUpdate.submit {
                guard followsLatest else { return }
                proxy.scrollTo("ai-bottom", anchor: .bottom)
            }
        }
    }

    /// The thread's name and the history / new-thread controls.
    private var threadHeader: some View {
        HStack(spacing: 6) {
            Text(chat.messages.isEmpty ? appLocalized("新对话") : chat.threadTitle)
                .font(.appUI(size: 13, weight: .semibold))
                .foregroundStyle(EditorTheme.primaryText)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            headerButtons
        }
        .padding(.leading, 14).padding(.trailing, 8)
        .frame(height: 40)
    }

    private var headerButtons: some View {
        HStack(spacing: 2) {
            AIIconButton(icon: .clock, help: "对话记录") {
                chat.refreshThreads()
                withAnimation(SpringMotion.panel) { showsHistory.toggle() }
            }
            AIIconButton(icon: .plus, help: "新对话") { chat.newThread() }
                .disabled(chat.isRunning || chat.messages.isEmpty)
            Menu {
                Button(appLocalized("打开 AI 工作区")) {
                    if let url = AgentBridgeServer.shared.workspaceURL { NSWorkspace.shared.open(url) }
                }
                Button(appLocalized("复制接入说明")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(AgentChatModel.installInstructions, forType: .string)
                }
                Divider()
                if !chat.messages.isEmpty {
                    Button(appLocalized("清空当前对话")) { chat.clear() }
                        .disabled(chat.isRunning)
                }
                Button(appLocalized("AI 助手设置…")) {
                    AppSettingsWindowController.shared.show(section: .ai)
                }
            } label: {
                AppLineIcon(kind: .ellipsis, size: 16)
                    .foregroundStyle(EditorTheme.secondaryText)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(AIPressStyle(radius: 6))
            .menuIndicator(.hidden)
            .fixedSize()
            .help(appLocalized("更多"))
        }
    }

}

/// Empty chats can be much shorter than the editor when the timeline is
/// expanded. The welcome actions scroll without moving the composer.
struct AssistantStartingPoints: View {
    let context: [String]
    let send: (String, Bool) -> Void
    private let suggestions: [(icon: AppLineIcon.Kind, text: String, prompt: String?, prepareSpeech: Bool)] = [
        (.scissors, "智能剪辑", "帮我智能剪辑这个项目。", true),
        (.subtitle, "生成中英双语字幕", nil, true),
        (.sparkle, "在开头做一个标题动画", nil, false),
        (.waveform, "加一段轻柔的背景音乐", nil, false)
    ]

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Spacer(minLength: 6)
                    VStack(alignment: .leading, spacing: 9) {
                        DogMark(size: 43).padding(.bottom, 4)
                        Text(appLocalized("想怎么改这段视频？"))
                            .font(.appUI(size: 17, weight: .semibold))
                            .foregroundStyle(EditorTheme.primaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !context.isEmpty {
                        Text(context.joined(separator: " · "))
                            .font(.appUI(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(EditorTheme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(appLocalized("助手会直接编辑当前项目。你可以预览结果，再决定是否撤销。"))
                        .font(.appUI(size: 12.5))
                        .foregroundStyle(EditorTheme.bodyText)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                    Rectangle().fill(EditorTheme.hairline).frame(height: 1).padding(.top, 3)
                    VStack(spacing: 2) {
                        ForEach(suggestions, id: \.text) { item in
                            let prompt = appLocalized(item.prompt ?? item.text)
                            Button { send(prompt, item.prepareSpeech) } label: {
                                HStack(spacing: 8) {
                                    AppLineIcon(kind: item.icon, size: 16)
                                        .foregroundStyle(EditorTheme.bodyText)
                                    Text(appLocalized(item.text))
                                        .font(.appUI(size: 13, weight: .medium))
                                        .foregroundStyle(EditorTheme.primaryText)
                                        .multilineTextAlignment(.leading)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 2)
                                    AppLineIcon(kind: .arrowRight, size: 13)
                                        .foregroundStyle(EditorTheme.tertiaryText)
                                }
                                .padding(.horizontal, 7)
                                .frame(minHeight: 36)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.editorToolbarPress)
                            .help(prompt)
                        }
                    }
                    .padding(.horizontal, -7)
                }
                .padding(.horizontal, 16).padding(.bottom, 16)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .bottomLeading)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

// MARK: - Isolated Composer (owns draft state so typing never rebuilds the chat list)

private struct AgentComposerView: View {
    @ObservedObject var chat: AgentChatModel
    @Binding var showsModelSettings: Bool
    @State private var draft = ""
    @Environment(\.libraryPageActive) private var pageActive
    @FocusState private var composerFocused: Bool

    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !chat.pendingAttachments.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            queueBar
            composerBox
        }
        .animation(SpringMotion.panel, value: chat.queued)
        .onChange(of: chat.currentThreadID) { _, _ in draft = "" }
        .onChange(of: pageActive) { _, active in if !active { composerFocused = false } }
        .onDisappear { composerFocused = false }
    }

    private func pickAttachments() {
        AppFilePanel.open(configure: { panel in
            panel.allowsMultipleSelection = true
            panel.allowedContentTypes = (AgentChatModel.imageExtensions.union(AgentChatModel.textExtensions))
                .compactMap { UTType(filenameExtension: $0) }
            panel.message = appLocalized("选择参考图片或文本文件")
        }) { urls in
            if let urls { chat.attach(urls) }
        }
    }

    private var composerBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !chat.pendingAttachments.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(chat.pendingAttachments) { attachment in
                            PendingAttachmentTile(attachment: attachment) { chat.removePendingAttachment(attachment.id) }
                        }
                    }
                    .padding(.horizontal, 2).padding(.top, 6)
                }
                .scrollIndicators(.never)
            }
            TextField(appLocalized(chat.messages.isEmpty ? "描述你想要的修改，⌘V 粘贴截图…"
                                    : chat.isRunning ? "补充说明，或问问它在做什么…" : "继续说…"),
                      text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.appUI(size: 14))
                .foregroundStyle(EditorTheme.primaryText)
                .lineLimit(2...8)
                .focused($composerFocused)
                .onSubmit(submit)
                .background(AgentComposerInputBridge(isFocused: pageActive && composerFocused, onSubmit: submit,
                    onPaste: { chat.pasteAttachments() }))
                .onPasteCommand(of: [.image, .fileURL]) { _ in chat.pasteAttachments() }
                .padding(.horizontal, 6).padding(.top, 4)
            HStack(spacing: 4) {
                AIIconButton(icon: .plus, help: "添加图片或文件（也可以直接粘贴或拖进来）", action: pickAttachments)
                    .disabled(chat.pendingAttachments.count >= AgentChatModel.maxAttachments)
                if !chat.pendingAttachments.isEmpty {
                    Text(verbatim: "\(chat.pendingAttachments.count) / \(AgentChatModel.maxAttachments)")
                        .font(.appUI(size: 12).monospacedDigit())
                        .foregroundStyle(EditorTheme.tertiaryText)
                }
                Spacer(minLength: 4)
                modelButton
                if chat.isRunning && canSend {
                    stopButton
                }
                primaryActionButton
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(EditorTheme.panelRaised))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(composerFocused ? EditorTheme.accent.opacity(0.55) : EditorTheme.hairline, lineWidth: 1)
        )
        .shadow(color: EditorTheme.contactShadow, radius: 3, y: 1)
        .padding(.horizontal, 10).padding(.bottom, 10)
        .animation(SpringMotion.micro, value: composerFocused)
    }

    /// The model and how hard it thinks, as one quiet button (Claude-style).
    private var modelButton: some View {
        Button { showsModelSettings.toggle() } label: {
            HStack(spacing: 5) {
                Circle().fill(chat.cliAccount == .signedOut ? EditorTheme.destructiveText : EditorTheme.success)
                    .frame(width: 6, height: 6)
                Text(modelButtonTitle)
                    .font(.appUI(size: 13))
                    .lineLimit(1)
                AppLineIcon(kind: showsModelSettings ? .chevronUp : .chevronDown, size: 11)
            }
            .foregroundStyle(showsModelSettings ? EditorTheme.primaryText : EditorTheme.secondaryText)
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(showsModelSettings ? EditorTheme.controlWell : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(AIPressStyle())
        .help(chat.modelLabel)
        .editorContentSizedPopover(isPresented: $showsModelSettings, width: 310) {
            ComposerModelPopover(chat: chat)
        }
    }

    private var modelButtonTitle: String {
        guard let model = chat.selectedCLIModel else { return chat.provider?.title ?? appLocalized("模型") }
        return chat.effortLabel.isEmpty ? model.name : model.name + " · " + chat.effortLabel
    }

    /// Dedicated Stop button shown alongside Queue/Send whenever a turn is running
    /// and the user has started typing a follow-up draft.
    private var stopButton: some View {
        Button { chat.stop() } label: {
            ZStack {
                if chat.isStopping {
                    ActivityRing(12)
                } else {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(EditorTheme.destructiveText)
                        .frame(width: 9, height: 9)
                }
            }
            .frame(width: 28, height: 30)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(EditorTheme.destructiveText.opacity(0.12)))
        }
        .buttonStyle(AIPressStyle())
        .disabled(chat.isStopping)
        .help(appLocalized(chat.isStopping ? "正在停止…" : "停止当前任务"))
        .accessibilityLabel(appLocalized("停止"))
    }

    private var primaryActionButton: some View {
        let stops = chat.isRunning && !canSend
        return Button {
            stops ? chat.stop() : submit()
        } label: {
            ZStack {
                if chat.isStopping && stops {
                    ActivityRing(12, tint: EditorTheme.onAccentFill)
                } else if stops {
                    RoundedRectangle(cornerRadius: 2, style: .continuous).frame(width: 10, height: 10)
                } else {
                    AppLineIcon(kind: .arrowRight, size: 17).rotationEffect(.degrees(-90))
                }
            }
            .foregroundStyle(chat.isRunning || canSend ? EditorTheme.onAccentFill : EditorTheme.tertiaryText)
            .frame(width: 30, height: 30)
            .background(Circle().fill(chat.isRunning || canSend ? EditorTheme.accent : EditorTheme.controlWell))
            .contentShape(Circle())
            .animation(SpringMotion.fade, value: canSend)
        }
        .buttonStyle(AIPressStyle())
        .disabled(chat.isStopping || !chat.isRunning && !canSend)
        .help(appLocalized(chat.isStopping ? "正在停止…" : stops ? "停止" : chat.isRunning ? "排队发送（当前任务结束后发出）" : "发送"))
        .accessibilityLabel(appLocalized(chat.isStopping ? "正在停止…" : stops ? "停止" : "发送"))
    }

    private func submit() {
        guard canSend, !chat.isStopping else { return }
        chat.send(draft)
        draft = ""
    }

    @ViewBuilder
    private var queueBar: some View {
        if !chat.queued.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(chat.queued.enumerated()), id: \.offset) { index, message in
                    HStack(spacing: 8) {
                        AppLineIcon(kind: .clock, size: 13).foregroundStyle(EditorTheme.tertiaryText)
                        Text(message.text).font(.appUI(size: 13)).foregroundStyle(EditorTheme.primaryText).lineLimit(2)
                        Spacer(minLength: 4)
                        AIIconButton(icon: .close, help: "取消这条", size: 22) { chat.removeQueued(at: index) }
                    }
                }
                HStack(spacing: 6) {
                    Text(appLocalized(chat.isStopping ? "正在打断…" : chat.isRunning ? "当前任务结束后自动发送" : "即将发送"))
                        .font(.appUI(size: 12)).foregroundStyle(EditorTheme.tertiaryText)
                    Spacer()
                    if chat.isRunning {
                        Button(appLocalized("立即打断并发送")) { chat.interruptWithQueued() }
                            .buttonStyle(AISmallButtonStyle(filled: true))
                            .disabled(chat.isStopping)
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(EditorTheme.panelRaised))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(EditorTheme.hairline, lineWidth: 1))
            .padding(.horizontal, 10).padding(.bottom, 6)
            .transition(.opacity.combined(with: .offset(y: 6)))
        }
    }
}

// MARK: - Message Rows

private struct MessageRow: View, @MainActor Equatable {
    let chat: AgentChatModel
    let message: AgentChatModel.Message
    let isRunning: Bool
    let isStreaming: Bool
    let canRevert: Bool
    let provider: AgentChatModel.Provider?
    let switchableProviders: [AgentChatModel.Provider]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.chat === rhs.chat && lhs.message == rhs.message && lhs.isRunning == rhs.isRunning
            && lhs.isStreaming == rhs.isStreaming && lhs.canRevert == rhs.canRevert
            && lhs.provider == rhs.provider && lhs.switchableProviders == rhs.switchableProviders
    }

    let onDismiss: () -> Void
    let onAction: (AgentChatModel.Message.Action) -> Void
    @State private var showsDetail = false
    @State private var showsRevertConflict = false
    @State private var stepsExpanded = false
    @State private var showAllStepGroups = false
    @State private var copied = false

    var body: some View {
        switch message.role {
        case .user: userTurn
        case .assistant: assistantText
        case .activity:
            let neutral = message.isProviderSwitch == true
                || message.text == appLocalized("已停止")
                || message.text == appLocalized("已打断，继续处理你的新消息")
                || message.text.hasPrefix(appLocalized("已切换到"))
            HStack(spacing: 6) {
                if neutral {
                    Circle().fill(EditorTheme.tertiaryText).frame(width: 5, height: 5).frame(width: 13)
                } else {
                    AppLineIcon(kind: .checkCircle, size: 13).foregroundStyle(EditorTheme.success)
                }
                Text(message.text).font(.appUI(size: 13)).foregroundStyle(EditorTheme.secondaryText)
            }
        case .steps: stepList
        case .result: resultCard
        case .error: errorCard
        }
    }

    private var userTurn: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if let attachments = message.attachments, !attachments.isEmpty {
                let images = attachments.filter { $0.kind == .image }
                let files = attachments.filter { $0.kind == .text }
                if images.count == 1, let image = images.first {
                    SentImage(attachment: image, size: CGSize(width: 200, height: 120))
                } else if !images.isEmpty {
                    AIFlowLayout(spacing: 6, alignment: .trailing) {
                        ForEach(images) { SentImage(attachment: $0, size: CGSize(width: 88, height: 64)) }
                    }
                }
                ForEach(files) { FileChip(attachment: $0) }
            }
            AIFoldableText(text: message.text, lineLimit: 4, lineSpacing: 2)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(EditorTheme.selectionWash))
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 32)
    }

    private var assistantText: some View {
        HStack(alignment: .top, spacing: 7) {
            DogMark(size: 18).padding(.top, 2)
            VStack(alignment: .leading, spacing: 6) {
                AgentMarkdownView(text: message.text, isStreaming: isStreaming)
                    .frame(maxWidth: 620, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !isStreaming && !message.text.isEmpty {
                    HStack(spacing: 2) {
                        if let meta = message.meta {
                            Text(meta).font(.appUI(size: 12)).foregroundStyle(EditorTheme.tertiaryText)
                                .lineLimit(1).padding(.trailing, 6)
                        }
                        AIIconButton(icon: copied ? .check : .paste, help: copied ? "已复制" : "复制", size: 24) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(message.text, forType: .string)
                            withAnimation(SpringMotion.micro) { copied = true }
                            Task { @MainActor in
                                try? await Task.sleep(for: .seconds(1.6))
                                withAnimation(SpringMotion.micro) { copied = false }
                            }
                        }
                        AIIconButton(icon: .refresh, help: "重新回答", size: 24) { chat.retry(message.id) }
                            .disabled(isRunning)
                        if copied {
                            Text(appLocalized("已复制"))
                                .font(.appUI(size: 12))
                                .foregroundStyle(EditorTheme.tertiaryText)
                                .padding(.leading, 4)
                                .transition(.opacity)
                        }
                    }
                }
            }
        }
    }

    /// The turn's edits, one row each without a nested ScrollView that would
    /// hijack trackpad scrolling from the outer conversation list.
    private var stepList: some View {
        let steps = message.steps ?? []
        let groups = AgentStepGroup.collect(steps)
        let cap = 12
        let visibleGroups = showAllStepGroups || groups.count <= cap ? groups : Array(groups.prefix(cap))
        return VStack(spacing: 0) {
            Button {
                withAnimation(SpringMotion.wash) { stepsExpanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Text(appLocalized("操作记录"))
                        .font(.appUI(size: 13, weight: .semibold))
                        .foregroundStyle(EditorTheme.primaryText)
                    Text(String(format: appLocalized("%lld 次"), Int64(steps.count)))
                        .font(.appUI(size: 13).monospacedDigit())
                        .foregroundStyle(EditorTheme.secondaryText)
                    Spacer(minLength: 0)
                    AppLineIcon(kind: stepsExpanded ? .chevronUp : .chevronDown, size: 11)
                        .foregroundStyle(EditorTheme.tertiaryText)
                }
                .padding(.horizontal, 10)
                .frame(height: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if stepsExpanded {
                VStack(spacing: 0) {
                    ForEach(visibleGroups) { group in
                        Rectangle().fill(EditorTheme.hairline).frame(height: 1)
                        AIStepGroupRow(group: group, onLocate: chat.locate)
                    }
                    if !showAllStepGroups && groups.count > cap {
                        Rectangle().fill(EditorTheme.hairline).frame(height: 1)
                        Button {
                            showAllStepGroups = true
                        } label: {
                            Text(String(format: appLocalized("展开其余 %lld 项"), Int64(groups.count - cap)))
                                .font(.appUI(size: 12))
                                .foregroundStyle(EditorTheme.accent)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(EditorTheme.panelRaised))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(EditorTheme.hairline, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// What the turn changed, with play and live-verified undo.
    private var resultCard: some View {
        let reverted = message.reverted == true
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                AppLineIcon(kind: reverted ? .undo : .check, size: 13)
                    .foregroundStyle(reverted ? EditorTheme.secondaryText : EditorTheme.success)
                Text(reverted ? appLocalized("已撤销这些修改") : message.text)
                    .font(.appUI(size: 13, weight: .semibold))
                    .foregroundStyle(EditorTheme.primaryText)
            }
            if let changes = message.changes, !reverted {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    ForEach(changes, id: \.label) { change in
                        GridRow {
                            Text(change.label).foregroundStyle(EditorTheme.secondaryText)
                            Text(change.value).foregroundStyle(EditorTheme.primaryText).monospacedDigit()
                        }
                    }
                }
                .font(.appUI(size: 13))
            }
            if !reverted {
                HStack(spacing: 6) {
                    if let time = firstStepTime {
                        Button { chat.preview(at: time) } label: {
                            HStack(spacing: 5) { AppLineIcon(kind: .play, size: 11); Text(appLocalized("预览")) }
                        }
                        .buttonStyle(AISmallButtonStyle(filled: true))
                    }
                    if canRevert {
                        Button(appLocalized("撤销本轮")) { showsRevertConflict = !chat.revert(message.id) }
                            .alert(appLocalized("未能撤销本轮修改"), isPresented: $showsRevertConflict) {
                                Button(appLocalized("好"), role: .cancel) {}
                            } message: {
                                Text(appLocalized("当前编辑已保留。请结束正在进行的操作，或用 ⌘Z 按顺序撤销后续修改。"))
                            }
                            .buttonStyle(AISmallButtonStyle(filled: false))
                            .disabled(isRunning)
                    }
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(EditorTheme.panelRaised))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(EditorTheme.hairline, lineWidth: 1))
    }

    private var firstStepTime: Double? {
        guard let turn = message.turn else { return nil }
        return chat.messages
            .filter { $0.role == .steps && $0.turn == turn }
            .flatMap { $0.steps ?? [] }
            .compactMap(\.time)
            .min()
    }

    private var errorCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(appLocalized("没有完成这次请求"))
                    .font(.appUI(size: 13, weight: .semibold))
                    .foregroundStyle(EditorTheme.destructiveText)
                Spacer(minLength: 4)
                AIIconButton(icon: .close, help: "关闭", size: 22, action: onDismiss)
            }
            Text(message.text)
                .font(.appUI(size: 13))
                .foregroundStyle(EditorTheme.primaryText)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                if message.action == .switchProvider {
                    let others = switchableProviders.filter { $0 != provider }
                    if others.isEmpty {
                        Button(appLocalized("换一个模型")) { onAction(.chooseModel) }
                            .buttonStyle(AISmallButtonStyle(filled: true))
                    } else {
                        Menu {
                            ForEach(others) { candidate in
                                Button(candidate.title) { chat.continueElsewhere(candidate, from: message.id) }
                            }
                        } label: {
                            Text(appLocalized("换个 AI 继续"))
                        }
                        .menuStyle(.button)
                        .buttonStyle(AISmallButtonStyle(filled: true))
                        .fixedSize()
                    }
                } else if let action = message.action {
                    Button(action == .signIn
                        ? String(format: appLocalized("重新登录 %@"), provider?.title ?? "")
                        : appLocalized("换一个模型")) { onAction(action) }
                        .buttonStyle(AISmallButtonStyle(filled: true))
                }
                if message.detail != nil {
                    Button(appLocalized(showsDetail ? "收起详情" : "查看详情")) {
                        withAnimation(SpringMotion.panel) { showsDetail.toggle() }
                    }
                    .buttonStyle(AISmallButtonStyle(filled: false))
                }
            }
            if showsDetail, let detail = message.detail {
                ScrollView {
                    Text(detail)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(EditorTheme.secondaryText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 160)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(EditorTheme.chrome(0.04)))
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(EditorTheme.destructiveText.opacity(0.07)))
    }
}

private struct AIStepGroupRow: View {
    let group: AgentStepGroup
    let onLocate: (Double) -> Void
    @State private var expanded = false

    var body: some View {
        if group.isRepeatedRead {
            VStack(spacing: 0) {
                Button {
                    withAnimation(SpringMotion.wash) { expanded.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        AppLineIcon(kind: .eye, size: 14).foregroundStyle(EditorTheme.secondaryText)
                        Text(group.title).font(.appUI(size: 13))
                            .foregroundStyle(EditorTheme.primaryText)
                        Spacer(minLength: 4)
                        Text(String(format: appLocalized("%lld 次"), Int64(group.steps.count)))
                            .font(.appUI(size: 12).monospacedDigit()).foregroundStyle(EditorTheme.tertiaryText)
                        AppLineIcon(kind: expanded ? .chevronUp : .chevronDown, size: 10)
                            .foregroundStyle(EditorTheme.tertiaryText)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if expanded {
                    ForEach(group.steps) { step in
                        Rectangle().fill(EditorTheme.hairline).frame(height: 1)
                        StepRow(step: step, onLocate: step.time.map { time in { onLocate(time) } })
                    }
                }
            }
        } else if let step = group.steps.first {
            StepRow(step: step, onLocate: step.time.map { time in { onLocate(time) } })
        }
    }
}

private struct StepRow: View {
    let step: AgentChatModel.Step
    let onLocate: (() -> Void)?
    @State private var hovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            row
            if let images = step.images, !images.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(images, id: \.self) { path in
                            StepThumbnail(path: path)
                        }
                    }
                }
                .scrollIndicators(.never)
                .padding(.leading, 34).padding(.trailing, 10).padding(.bottom, 8)
            }
        }
    }

    private var row: some View {
        HStack(alignment: .top, spacing: 8) {
            ZStack {
                if step.readOnlyMethod != nil {
                    AppLineIcon(kind: .eye, size: 14).foregroundStyle(EditorTheme.secondaryText)
                } else {
                    Circle().fill(EditorTheme.success)
                    AppLineIcon(kind: .check, size: 9).foregroundStyle(.white)
                }
            }
            .frame(width: 16, height: 16)
            .padding(.top, 1)
            VStack(alignment: .leading, spacing: 1) {
                Text(step.title)
                    .font(.appUI(size: 13, weight: .medium))
                    .foregroundStyle(EditorTheme.primaryText)
                if let detail = step.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(EditorTheme.tertiaryText)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            if let onLocate {
                Button(appLocalized("定位"), action: onLocate)
                    .buttonStyle(.plain)
                    .font(.appUI(size: 12))
                    .foregroundStyle(hovered ? EditorTheme.accent : EditorTheme.tertiaryText)
                    .onHover { hovered = $0 }
                    .help(appLocalized("把播放头移到这里"))
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
    }
}

private struct StepSpinner: View {
    @State private var turning = false
    var body: some View {
        Circle()
            .trim(from: 0, to: 0.7)
            .stroke(EditorTheme.accent, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
            .frame(width: 13, height: 13)
            .rotationEffect(.degrees(turning ? 360 : 0))
            .frame(width: 16, height: 16)
            .onAppear {
                guard !RecorderMotion.reduces else { return }
                withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) { turning = true }
            }
    }
}

/// "12 秒" that keeps counting while a turn runs.
private struct ElapsedText: View {
    let since: Date
    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { context in
            Text(AgentChatModel.elapsedText(context.date.timeIntervalSince(since)))
                .font(.appUI(size: 12).monospacedDigit())
                .foregroundStyle(EditorTheme.tertiaryText)
        }
    }
}

/// Only the meter has a display clock. The conversation and timeline
/// don't need to redraw at the rate of the five bars.
private struct AssistantMeter: View {
    @Environment(\.libraryPageActive) private var visible
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.scenePhase) private var phase

    var body: some View {
        let paused = !visible || reduce || phase == .background
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: paused)) { tick in
            Canvas { context, size in
                let t = paused ? 0 : tick.date.timeIntervalSinceReferenceDate
                let width = size.width / 5
                for i in 0..<5 {
                    let p = Double(i) / 5
                    let wave = abs(sin(t * 3.6 + 2.3 * p)) * 0.44 + 0.3 + cos(t * 12.2 + Double(i) * 0.93) * 0.29
                    let envelope = 0.42 + 0.58 * sin(p * .pi)
                    let height = max(2.2, min(1, 0.8 * wave * envelope * 1.12) * size.height)
                    let rect = CGRect(x: (Double(i) + 0.16) * width, y: (size.height - height) / 2,
                                      width: width * 0.68, height: height)
                    context.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(EditorTheme.focus))
                }
            }
        }.frame(width: 19, height: 18).accessibilityHidden(true)
    }
}

/// The one "working" row of a turn: what it is doing now, its live thinking
/// (folded to two lines, expandable), and a progress bar for long work.
struct LiveActivityRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let activity: AgentChatModel.Activity?
    let startedAt: Date?
    @State private var expanded = false

    var body: some View {
        let title = activity?.title ?? appLocalized("正在思考")
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 9) {
                AssistantMeter()
                Text(title)
                    .font(.appUI(size: 13, weight: .medium))
                    .foregroundStyle(EditorTheme.focus)
                    .lineLimit(2)
                    .id(title)
                    .transition(reduceMotion ? .identity : .monoReplacement)
                    .animation(reduceMotion ? nil : SpringMotion.standard, value: title)
                Spacer(minLength: 0)
                if let startedAt { ElapsedText(since: startedAt).fixedSize() }
                if let thought = activity?.thought, !thought.isEmpty {
                    Button {
                        withAnimation(SpringMotion.panel) { expanded.toggle() }
                    } label: {
                        AppLineIcon(kind: expanded ? .chevronUp : .chevronDown, size: 11)
                            .foregroundStyle(EditorTheme.tertiaryText)
                            .frame(width: 22, height: 22).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(appLocalized(expanded ? "收起" : "展开它正在想的内容"))
                }
            }
            if let progress = activity?.progress {
                VStack(alignment: .leading, spacing: 4) {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(EditorTheme.controlWell)
                            Capsule().fill(EditorTheme.accent).frame(width: max(proxy.size.width * progress, 4))
                        }
                    }
                    .frame(height: 4)
                    if let detail = activity?.detail {
                        Text(detail).font(.appUI(size: 12).monospacedDigit()).foregroundStyle(EditorTheme.tertiaryText)
                    }
                }
                .padding(.leading, 24)
                .animation(.linear(duration: 0.2), value: progress)
            } else if let detail = activity?.detail, !detail.isEmpty {
                Text(detail).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(EditorTheme.tertiaryText)
                    .lineLimit(1).truncationMode(.middle).padding(.leading, 24)
            }
            if let thought = activity?.thought, !thought.isEmpty {
                Text(thought.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(.appUI(size: 12.5))
                    .lineSpacing(2)
                    .foregroundStyle(EditorTheme.tertiaryText)
                    .lineLimit(expanded ? 12 : 2)
                    .truncationMode(.head)
                    .padding(.leading, 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// A preview frame the AI rendered, shown in its step; click to open.
private struct StepThumbnail: View {
    let path: String
    @State private var image: NSImage?

    init(path: String) {
        self.path = path
        self._image = State(initialValue: AttachmentThumbnails.cached(path))
    }

    var body: some View {
        ZStack {
            Color(white: 0.16)
            if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: .fit) }
        }
        .frame(width: 112, height: 63)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(EditorTheme.hairline, lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
        .help(URL(fileURLWithPath: path).lastPathComponent)
        .task(id: path) {
            if image == nil { image = await AttachmentThumbnails.load(path) }
        }
    }
}

// MARK: Attachments

/// An image the user sent, shown as a picture above their words.
private struct SentImage: View {
    let attachment: AgentChatModel.Attachment
    let size: CGSize
    @State private var image: NSImage?

    init(attachment: AgentChatModel.Attachment, size: CGSize) {
        self.attachment = attachment
        self.size = size
        self._image = State(initialValue: AttachmentThumbnails.cached(attachment.path))
    }

    var body: some View {
        ZStack {
            EditorTheme.controlWell
            if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(EditorTheme.hairline, lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture { NSWorkspace.shared.open(URL(fileURLWithPath: attachment.path)) }
        .help(attachment.name)
        .task(id: attachment.path) {
            if image == nil { image = await AttachmentThumbnails.load(attachment.path) }
        }
    }
}

/// A text file the user sent: name and precomputed size (zero main-thread I/O).
private struct FileChip: View {
    let attachment: AgentChatModel.Attachment
    @State private var sizeLabel: String

    init(attachment: AgentChatModel.Attachment) {
        self.attachment = attachment
        if let bytes = attachment.byteSize {
            self._sizeLabel = State(initialValue: ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
        } else {
            self._sizeLabel = State(initialValue: "")
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            AppLineIcon(kind: .list, size: 13).foregroundStyle(EditorTheme.secondaryText)
            Text(attachment.name).font(.appUI(size: 13)).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(EditorTheme.primaryText)
            if !sizeLabel.isEmpty {
                Text(sizeLabel)
                    .font(.appUI(size: 12)).foregroundStyle(EditorTheme.tertiaryText)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(EditorTheme.panelRaised))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(EditorTheme.hairline, lineWidth: 1))
        .onTapGesture { NSWorkspace.shared.open(URL(fileURLWithPath: attachment.path)) }
        .task(id: attachment.path) {
            if sizeLabel.isEmpty { sizeLabel = await AttachmentThumbnails.sizeTextAsync(attachment.path) }
        }
    }
}

/// An attachment waiting in the composer: a 56 pt square with ×.
private struct PendingAttachmentTile: View {
    let attachment: AgentChatModel.Attachment
    let onRemove: () -> Void
    @State private var image: NSImage?
    @State private var lineLabel: String

    init(attachment: AgentChatModel.Attachment, onRemove: @escaping () -> Void) {
        self.attachment = attachment
        self.onRemove = onRemove
        self._image = State(initialValue: attachment.kind == .image ? AttachmentThumbnails.cached(attachment.path) : nil)
        if let lines = attachment.lineCount {
            self._lineLabel = State(initialValue: String(format: appLocalized("%lld 行"), Int64(lines)))
        } else {
            self._lineLabel = State(initialValue: "")
        }
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if attachment.kind == .image {
                    ZStack {
                        EditorTheme.controlWell
                        if let image {
                            Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                        } else {
                            ActivityRing()
                        }
                    }
                    .frame(width: 56, height: 56)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(attachment.name).font(.appUI(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(EditorTheme.primaryText)
                        if !lineLabel.isEmpty {
                            Text(lineLabel)
                                .font(.appUI(size: 11)).foregroundStyle(EditorTheme.secondaryText)
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(width: 100, height: 56, alignment: .leading)
                    .background(EditorTheme.controlWell)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(EditorTheme.hairline, lineWidth: 1))
            .help(attachment.name)
            Button(action: onRemove) {
                AppLineIcon(kind: .close, size: 9)
                    .foregroundStyle(EditorTheme.panelRaised)
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(EditorTheme.primaryText))
            }
            .buttonStyle(.plain)
            .offset(x: 6, y: -6)
            .accessibilityLabel(appLocalized("移除附件"))
        }
        .task(id: attachment.path) {
            if attachment.kind == .image {
                if image == nil { image = await AttachmentThumbnails.load(attachment.path) }
            } else if lineLabel.isEmpty {
                lineLabel = await AttachmentThumbnails.lineTextAsync(attachment.path)
            }
        }
    }
}

/// Cached, downsampled thumbnails so scrolling never re-decodes 5K screenshots.
@MainActor
private enum AttachmentThumbnails {
    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 64
        return c
    }()

    static func cached(_ path: String) -> NSImage? {
        cache.object(forKey: path as NSString)
    }

    static func load(_ path: String) async -> NSImage? {
        if let hit = cached(path) { return hit }
        let decoded = await Task.detached(priority: .userInitiated) { () -> NSImage? in
            let url = URL(fileURLWithPath: path) as CFURL
            guard let source = CGImageSourceCreateWithURL(url, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 480,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                  ] as CFDictionary) else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }.value
        if let decoded { cache.setObject(decoded, forKey: path as NSString) }
        return decoded
    }

    static func sizeTextAsync(_ path: String) async -> String {
        await Task.detached(priority: .utility) {
            let bytes = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
            return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        }.value
    }

    static func lineTextAsync(_ path: String) async -> String {
        await Task.detached(priority: .utility) {
            let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            let count = max(1, text.split(separator: "\n", omittingEmptySubsequences: false).count)
            return String(format: appLocalized("%lld 行"), Int64(count))
        }.value
    }
}

// MARK: Model picker

/// Fixed-height model picker so switching between Codex, Claude, and
/// Antigravity never moves or resizes the popover under the pointer. Shows the
/// top 3 mainstream models by default; remaining models fold under "更多模型".
private struct ComposerModelPopover: View {
    @ObservedObject var chat: AgentChatModel
    @State private var showsMoreModels = false

    private static let popoverWidth: CGFloat = 310
    private static let popoverHeight: CGFloat = 460
    private static let primaryLimit = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if chat.switchableProviders.count > 1 {
                providerSection
                divider
            }
            modelListArea
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if let model = chat.selectedCLIModel, model.efforts.count > 1 {
                divider
                effortSection(model: model, efforts: model.efforts)
            }
            divider
            accountRow
        }
        .padding(6)
        .frame(width: Self.popoverWidth, height: Self.popoverHeight)
        .transaction { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
        .onChange(of: chat.provider) { _, _ in showsMoreModels = false }
    }

    @ViewBuilder
    private var modelListArea: some View {
        if chat.provider == .codex, chat.codexModels.isEmpty, chat.codexModelsFailed {
            VStack(alignment: .leading, spacing: 8) {
                section("模型")
                HStack(spacing: 8) {
                    Text(appLocalized("没能读取模型列表。"))
                        .font(.appUI(size: 13)).foregroundStyle(EditorTheme.secondaryText)
                    Button(appLocalized("重试")) { chat.loadCodexModels() }
                        .buttonStyle(AISmallButtonStyle(filled: false))
                }
                .padding(.horizontal, 10)
            }
        } else if chat.cliModels.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                section("模型")
                ActivityRing()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onAppear {
                        if chat.provider == .codex { chat.loadCodexModels() }
                        else if chat.provider == .gemini { chat.refreshAntigravityAccount() }
                    }
            }
        } else {
            let current = chat.cliModels.filter { !AgentChatModel.isOlder($0) }
            let older = chat.cliModels.filter { AgentChatModel.isOlder($0) }
            let ordered = current.isEmpty ? chat.cliModels : current
            let primary = Array(ordered.prefix(Self.primaryLimit))
            let extra = Array(ordered.dropFirst(Self.primaryLimit)) + (current.isEmpty ? [] : older)
            let selectedInExtra = extra.contains { $0.slug == chat.selectedCLIModel?.slug }
            let expanded = showsMoreModels || selectedInExtra

            VStack(alignment: .leading, spacing: 0) {
                section("模型")
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(primary) { model in
                            modelRow(model)
                        }
                        if !extra.isEmpty {
                            Button {
                                showsMoreModels.toggle()
                            } label: {
                                HStack(spacing: 6) {
                                    Text(appLocalized("更多模型")).font(.appUI(size: 12.5))
                                    Text(verbatim: "\(extra.count)").font(.appUI(size: 12).monospacedDigit())
                                        .foregroundStyle(EditorTheme.tertiaryText)
                                    Spacer()
                                    AppLineIcon(kind: expanded ? .chevronUp : .chevronDown, size: 10)
                                }
                                .foregroundStyle(EditorTheme.secondaryText)
                                .padding(.horizontal, 10).frame(height: 30)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(AIPressStyle(radius: 8))
                            if expanded {
                                ForEach(extra) { model in modelRow(model) }
                            }
                        }
                    }
                    .padding(.bottom, 4)
                }
                .scrollIndicators(.automatic)
                .clipped()
            }
        }
    }

    private var providerSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            section("AI")
            let providers = chat.switchableProviders
            EditorSegmentedControl(
                options: providers,
                title: { $0.shortTitle },
                compactTitle: { $0 == .gemini ? "AGY" : nil },
                accessibilityTitle: { $0.title },
                optionHelp: { $0.title },
                selection: Binding(
                    get: { chat.provider ?? providers.first ?? .codex },
                    set: { chat.switchProvider(to: $0) }
                )
            )
            .disabled(chat.isRunning)
            .padding(.horizontal, 6)
            if !chat.messages.isEmpty {
                Text(appLocalized("切换后接着当前对话继续。"))
                    .font(.appUI(size: 12)).foregroundStyle(EditorTheme.tertiaryText)
                    .padding(.horizontal, 10).padding(.top, 2)
            }
        }
    }

    private func section(_ title: String) -> some View {
        Text(appLocalized(title))
            .font(.appUI(size: 12))
            .foregroundStyle(EditorTheme.tertiaryText)
            .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 4)
    }

    private var divider: some View {
        Rectangle().fill(EditorTheme.hairline).frame(height: 1).padding(.horizontal, 8).padding(.vertical, 6)
    }

    private func modelRow(_ model: AgentChatModel.CodexModel) -> some View {
        let selected = chat.selectedCLIModel?.slug == model.slug
        return Button {
            chat.selectCLIModel(model)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.name)
                        .font(.appUI(size: 14, weight: .medium))
                        .foregroundStyle(EditorTheme.primaryText)
                    let desc = chat.modelUse(model)
                    if !desc.isEmpty {
                        Text(desc)
                            .font(.appUI(size: 12))
                            .foregroundStyle(EditorTheme.secondaryText)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                AppLineIcon(kind: .check, size: 14)
                    .foregroundStyle(EditorTheme.accent)
                    .padding(.top, 2)
                    .opacity(selected ? 1 : 0)
                    .scaleEffect(selected ? 1 : 0.6)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .contentShape(Rectangle())
            .animation(SpringMotion.micro, value: selected)
        }
        .buttonStyle(AIPressStyle(radius: 8))
    }

    private func effortSection(model: AgentChatModel.CodexModel, efforts: [String]) -> some View {
        let current = chat.cliEffort.isEmpty ? model.defaultEffort : chat.cliEffort
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(appLocalized("思考强度")).font(.appUI(size: 13)).foregroundStyle(EditorTheme.primaryText)
                Spacer()
                Text(AgentChatModel.effortName(current)).font(.appUI(size: 13)).foregroundStyle(EditorTheme.secondaryText)
            }
            EditorSegmentedControl(
                options: efforts,
                title: { AgentChatModel.effortName($0) },
                selection: Binding(get: { efforts.contains(current) ? current : efforts[0] },
                                   set: { chat.setCLIEffort($0) })
            )
            Text(AgentChatModel.effortHint(current))
                .font(.appUI(size: 12))
                .foregroundStyle(EditorTheme.tertiaryText)
        }
        .padding(.horizontal, 10).padding(.bottom, 4)
    }

    private var accountRow: some View {
        HStack(spacing: 8) {
            let statusColor: Color = switch chat.cliAccount {
            case .signedIn: EditorTheme.success
            case .signedOut: EditorTheme.destructiveText
            case .signingIn, .checking, .unknown: EditorTheme.tertiaryText
            }
            let statusText: String = switch chat.cliAccount {
            case .signedIn: appLocalized("已登录")
            case .signedOut: appLocalized("未登录")
            case .signingIn: appLocalized("等待登录…")
            case .checking, .unknown: appLocalized("检查中…")
            }
            Circle().fill(statusColor).frame(width: 6, height: 6)
            Text((chat.provider?.title ?? "") + " · " + statusText)
                .font(.appUI(size: 13)).foregroundStyle(EditorTheme.secondaryText)
            Spacer()
            if chat.cliAccount == .signedOut {
                Button(appLocalized("登录")) {
                    if let provider = chat.provider { chat.signIn(provider) }
                }
                .buttonStyle(AISmallButtonStyle(filled: true))
            } else if chat.cliAccount == .signingIn {
                Button(appLocalized("刷新")) {
                    if let provider = chat.provider { chat.refreshAccount(provider) }
                }
                .buttonStyle(AISmallButtonStyle(filled: false))
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .onAppear {
            if let provider = chat.provider, chat.cliAccount == .unknown { chat.refreshAccount(provider) }
        }
    }
}

// MARK: History

private struct ThreadHistoryPopover: View {
    @ObservedObject var chat: AgentChatModel
    let onClose: () -> Void

    var body: some View {
        let others = chat.threads.filter { $0.id != chat.currentThreadID }
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(appLocalized("对话记录"))
                    .font(.appUI(size: 13, weight: .semibold))
                    .foregroundStyle(EditorTheme.primaryText)
                Spacer()
                Button {
                    chat.newThread()
                    onClose()
                } label: {
                    HStack(spacing: 4) { AppLineIcon(kind: .plus, size: 11); Text(appLocalized("新对话")) }
                }
                .buttonStyle(AISmallButtonStyle(filled: false))
                .disabled(chat.isRunning || chat.messages.isEmpty)
            }
            .padding(.leading, 10).padding(.trailing, 4).padding(.vertical, 4)
            Rectangle().fill(EditorTheme.hairline).frame(height: 1).padding(.vertical, 4)
            if others.isEmpty {
                Text(appLocalized("还没有更早的对话。开始新对话后，当前这段会保存在这里。"))
                    .font(.appUI(size: 13))
                    .foregroundStyle(EditorTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10).padding(.vertical, 8)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(others) { thread in
                            ThreadRow(thread: thread, disabled: chat.isRunning) {
                                chat.openThread(thread.id)
                                onClose()
                            } onDelete: {
                                chat.deleteThread(thread.id)
                            }
                        }
                    }
                }
                .frame(maxHeight: 320)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(6)
        .frame(maxWidth: 300)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(EditorTheme.panelRaised))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(EditorTheme.hairline, lineWidth: 1))
        .shadow(color: .black.opacity(0.04), radius: 1, y: 0.5)
        .shadow(color: .black.opacity(0.12), radius: 16, y: 6)
    }
}

private struct ThreadRow: View {
    let thread: AgentChatModel.ThreadSummary
    let disabled: Bool
    let onOpen: () -> Void
    let onDelete: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(thread.title).font(.appUI(size: 14)).lineLimit(1)
                    .foregroundStyle(EditorTheme.primaryText)
                Text(thread.date, format: .relative(presentation: .named))
                    .font(.appUI(size: 12)).foregroundStyle(EditorTheme.tertiaryText)
            }
            Spacer(minLength: 4)
            if hovered && !disabled {
                AIIconButton(icon: .trash, help: "删除这段对话", size: 24, action: onDelete)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(EditorTheme.chrome(hovered && !disabled ? 0.045 : 0)))
        .contentShape(Rectangle())
        .opacity(disabled ? 0.5 : 1)
        .onTapGesture { if !disabled { onOpen() } }
        .onHover { hovered = $0 }
        .animation(SpringMotion.micro, value: hovered)
    }
}

// MARK: Small controls

private struct AIIconButton: View {
    let icon: AppLineIcon.Kind
    let help: String
    var size: CGFloat = 28
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            AppLineIcon(kind: icon, size: size > 24 ? 15 : 13)
                .foregroundStyle(EditorTheme.secondaryText)
                .frame(width: size, height: size)
                .contentShape(Rectangle())
        }
        .buttonStyle(AIPressStyle(radius: 6))
        .opacity(isEnabled ? 1 : 0.4)
        .help(appLocalized(help))
        .accessibilityLabel(appLocalized(help))
    }
}

private struct AIPressStyle: ButtonStyle {
    var radius: CGFloat = 8
    func makeBody(configuration: ButtonStyleConfiguration) -> some View {
        EditorToolbarPressButtonStyle(cornerRadius: radius).makeBody(configuration: configuration)
    }
}

private struct AISmallButtonStyle: ButtonStyle {
    let filled: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.appUI(size: 13))
            .foregroundStyle(filled ? EditorTheme.onAccentFill : EditorTheme.secondaryText)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(filled ? EditorTheme.accent.opacity(configuration.isPressed ? 0.85 : 1)
                             : EditorTheme.chrome(configuration.isPressed ? 0.06 : 0)))
            .contentShape(Rectangle())
    }
}

/// Wraps chips onto as many rows as they need.
private struct AIFlowLayout: Layout {
    var spacing: CGFloat = 6
    var alignment: HorizontalAlignment = .leading

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { y += rowHeight + spacing; x = 0; rowHeight = 0 }
            x += size.width + spacing
            maxX = max(maxX, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: proposal.width ?? maxX, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var rows: [[(Subviews.Element, CGSize)]] = [[]]
        var x: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > bounds.width { rows.append([]); x = 0 }
            rows[rows.count - 1].append((view, size))
            x += size.width + spacing
        }
        var y = bounds.minY
        for row in rows {
            let rowWidth = row.reduce(0) { $0 + $1.1.width } + spacing * CGFloat(max(row.count - 1, 0))
            var cursor = alignment == .trailing ? bounds.maxX - rowWidth : bounds.minX
            let height = row.map(\.1.height).max() ?? 0
            for (view, size) in row {
                view.place(at: CGPoint(x: cursor, y: y), proposal: ProposedViewSize(size))
                cursor += size.width + spacing
            }
            y += height + spacing
        }
    }
}

/// ⌘K: a one-line request over the canvas. Always dismissible via Esc or close
/// button, even before a provider is connected, and never steals sidebar attachments.
struct EditorQuickPrompt: View {
    @ObservedObject private var chat = AgentChatModel.shared
    let onSend: () -> Void
    let onClose: () -> Void
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 10) {
            AppLineIcon(kind: .sparkle, size: 15)
                .foregroundStyle(EditorTheme.accent)
            TextField(appLocalized(chat.provider == nil ? "先在左侧 AI 页连接一个 AI" : "让 AI 修改这个视频…"), text: $draft)
                .textFieldStyle(.plain)
                .font(.appUI(size: 15))
                .foregroundStyle(EditorTheme.primaryText)
                .focused($focused)
                .disabled(chat.provider == nil || chat.isStopping)
                .onSubmit(send)
            if chat.provider != nil {
                Text(appLocalized("↵ 发送"))
                    .font(.appUI(size: 12))
                    .foregroundStyle(EditorTheme.tertiaryText)
            }
            AIIconButton(icon: .close, help: "关闭", size: 24, action: onClose)
                .keyboardShortcut(.cancelAction)
        }
        .padding(.leading, 14).padding(.trailing, 8)
        .frame(width: 520, height: 48)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(EditorTheme.panelRaised))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(EditorTheme.hairline, lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 20, y: 8)
        .onExitCommand(perform: onClose)
        .onAppear { if chat.provider != nil { focused = true } }
        .onChange(of: focused) { _, isFocused in if !isFocused, draft.isEmpty, chat.provider != nil { onClose() } }
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, chat.provider != nil, !chat.isStopping else { return }
        chat.send(text, includePendingAttachments: false)
        draft = ""
        onSend()
    }
}
