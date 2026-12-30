import AppKit
import SwiftUI

enum PermissionOnboardingStyle {
    static let size = DogLanding.card
    static let background = SkyInk.tools
    static let buttonRadius: CGFloat = 11
}

/// The welcome and permission states share one regular window. Returning
/// from System Settings refreshes the rows without stealing focus.
struct RequiredRecordingPermissionView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var presentation: PermissionOnboardingPresentation
    var isReview = false
    var onContinue: (() -> Void)?
    var onOpenSettings: ((RequiredRecordingPermissionKind) -> Void)?
    var onReplay: (() -> Void)?
    var onLeaveReview: (() -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focusedPermission: RequiredRecordingPermissionKind?

    var body: some View {
        GeometryReader { proxy in
            let factor = DogLanding.scale(in: proxy.size)
            ZStack {
                LinearGradient(colors: [EditorTheme.backgroundDeep, EditorTheme.toolSurface],
                               startPoint: .leading, endPoint: .center)
                    .allowsHitTesting(false)
                DogPortrait()
                    .opacity(presentation.isIntroAnimating ? 0 : 1)
                    .offset(x: DogLanding.left, y: DogLanding.top)
                if let issue = presentation.openError {
                    projectIssuePage(issue)
                        .frame(width: 308, alignment: .leading)
                        .offset(x: 177)
                        .transition(pageTransition)
                } else if presentation.showsAccess {
                    permissionPage
                        .frame(width: 348, alignment: .leading)
                        .offset(x: 196)
                        .transition(pageTransition)
                } else {
                    welcomePage.frame(width: 308, alignment: .leading)
                        .offset(x: 177)
                        .transition(pageTransition)
                }
                chrome
            }
            .foregroundStyle(EditorTheme.primaryText)
            .frame(width: DogLanding.card.width, height: DogLanding.card.height)
            .scaleEffect(factor)
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(EditorTheme.toolSurface)
        .allowsHitTesting(!presentation.isIntroAnimating && !presentation.isOpeningProject)
        .firstUseTour(.permissions, enabled: presentation.showsSteps && presentation.showsAccess && presentation.isTourReady)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(RecorderAccessibilityID.permissionGate)
        .appControlFocusAppearance()
        .animation(reduceMotion ? nil : SpringMotion.fade, value: presentation.openError != nil)
        .onChange(of: model.permissionTourAccess, initial: true) { _, access in
            FirstUseTourController.controller(for: .permissions).updatePermissions(access)
        }
        .task(id: presentation.isTourReady && presentation.showsAccess) {
            guard presentation.isTourReady, presentation.showsAccess else { return }
            if model.showsRequiredPermissionGate { model.beginRequiredPermissionOnboardingIfNeeded() }
            while !Task.isCancelled, presentation.isTourReady, presentation.showsAccess {
                if model.phase == .setup {
                    await model.verifyRequiredRecordingPermissions()
                } else if isReview {
                    model.refreshRequiredRecordingPermissions()
                } else { return }
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
            }
        }
    }

    private var pageTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 8))
    }

    private func navigate(access: Bool) {
        focusedPermission = nil
        presentation.lastSettings = nil
        presentation.showsSteps = false
        withAnimation(SpringMotion.standard) { presentation.showsAccess = access }
    }

    private var chrome: some View {
        VStack {
            HStack(spacing: 6) {
                Button { onReplay?() } label: {
                    HStack(spacing: 6) {
                        AppLineIcon(kind: .replay, size: 16)
                        Text(appLocalized("重播开场")).font(.appUI(size: 12, weight: .medium))
                    }.padding(.horizontal, 9).frame(height: 30)
                }
                .buttonStyle(.editorToolbarPress)
                .accessibilityIdentifier("welcome.replay")
                Spacer()
                EditorAppearanceToggleButton()
            }
            .padding(.leading, 60)
            Spacer()
            HStack(spacing: 6) {
                AppLineIcon(kind: .shield, size: 14)
                Text(appLocalized("仅在启用时请求麦克风和摄像头权限。"))
                    .font(.appUI(size: 11.5))
                Spacer()
                if presentation.openError == nil {
                    if !isReview {
                        textAction("项目库", icon: .projects) { ProjectLibraryWindow.shared.show() }
                    }
                    if isReview {
                        textAction("返回工作区", icon: .arrowRight) { onLeaveReview?() }
                    } else if presentation.showsAccess {
                        textAction("打开项目", icon: .folder, opening: presentation.isOpeningProject) { model.openProjectPicker() }
                    } else {
                        textAction("单独录制摄像头", icon: .camera) { model.openCameraStudio() }
                    }
                }
            }
            .padding(.horizontal, 6)
        }
        .padding(20)
        .foregroundStyle(EditorTheme.secondaryText)
    }

    private var continuationProject: URL? {
        WindowCoordinator.activeEditorModel?.currentSession?.packageURL ?? model.recentProjects.first
    }

    private var welcomeNote: String {
        if isReview { return "重温录制和剪辑的常用操作。" }
        return continuationProject == nil ? "录下屏幕，或打开已有的项目。" : "录下屏幕，或继续上次的剪辑。"
    }

    private var welcomePage: some View {
        VStack(alignment: .leading, spacing: 0) {
            DogSignature(size: 48)
            Text(appLocalized(welcomeNote))
                .font(.appUI(size: 14)).foregroundStyle(EditorTheme.secondaryText)
                .padding(.top, 9).padding(.bottom, 31)
            Button {
                guard !presentation.isIntroAnimating, !presentation.isOpeningProject else { return }
                if model.hasRequiredRecordingPermissions && !isReview { onContinue?() }
                else { navigate(access: true) }
            } label: {
                label(isReview ? "查看录制准备" : "打开录制条", icon: .record)
            }
            .buttonStyle(PermissionActionButtonStyle(primary: true))
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("welcome.record")
            if isReview {
                Button { onContinue?() } label: { label("重看使用引导", icon: .editorLayout) }
                    .buttonStyle(PermissionActionButtonStyle())
                    .disabled(!model.hasRequiredRecordingPermissions)
                    .padding(.top, 10)
            } else if let project = continuationProject {
                let name = project.deletingPathExtension().lastPathComponent
                Button { model.requestOpenProject(at: project) } label: {
                    label("继续剪辑", icon: .editorLayout, detail: name, opening: presentation.isOpeningProject)
                }
                .buttonStyle(PermissionActionButtonStyle())
                .help(project.path)
                .accessibilityIdentifier("welcome.resume")
                .padding(.top, 10)
                HStack(spacing: 4) {
                    textAction("打开其他项目…", icon: .folder) { model.openProjectPicker() }
                        .accessibilityIdentifier("welcome.open")
                    Spacer(minLength: 0)
                    if model.recentProjects.contains(where: { $0 != project }) {
                        EditorActionMenu(title: "最近项目", items: recent) {
                            HStack(spacing: 5) {
                                AppLineIcon(kind: .clock, size: 13)
                                Text(appLocalized("最近项目"))
                                AppLineIcon(kind: .chevronDown, size: 11)
                            }
                            .font(.appUI(size: 12, weight: .medium))
                            .padding(.horizontal, 5).frame(height: 30)
                        }
                    }
                }
                .foregroundStyle(EditorTheme.secondaryText)
                .padding(.top, 8)
            } else {
                Button { model.openProjectPicker() } label: {
                    label("打开项目", icon: .folder, detail: "⌘O", opening: presentation.isOpeningProject)
                }
                .buttonStyle(PermissionActionButtonStyle())
                .accessibilityIdentifier("welcome.open")
                .padding(.top, 10)
            }
        }
    }

    private var recent: [RecorderMenuItem] {
        model.recentProjects.prefix(10).map { url in
            .action(url.deletingPathExtension().lastPathComponent) { model.requestOpenProject(at: url) }
        }
    }

    private func projectIssuePage(_ issue: PermissionOnboardingPresentation.ProjectIssue) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            DogSignature(size: 25)
            Text(appLocalized("暂时无法打开项目"))
                .font(.appUI(size: 22, weight: .semibold))
                .padding(.top, 20)
            Text(verbatim: issue.name)
                .font(.appUI(size: 14, weight: .medium))
                .lineLimit(1).truncationMode(.middle).help(issue.name)
                .padding(.top, 12)
            Text(verbatim: issue.message)
                .font(.appUI(size: 13)).foregroundStyle(EditorTheme.secondaryText)
                .lineSpacing(3).lineLimit(5).textSelection(.enabled)
                .help(issue.message)
                .padding(.top, 5).padding(.bottom, 26)
            Button { model.openProjectPicker() } label: {
                label("打开其他项目…", icon: .folder, opening: presentation.isOpeningProject)
            }
            .buttonStyle(PermissionActionButtonStyle(primary: true))
            textAction("返回", icon: .arrowLeft) { presentation.openError = nil }
                .keyboardShortcut(.cancelAction)
                .padding(.top, 10)
        }
        .accessibilityIdentifier("welcome.open.error")
    }

    private var permissionPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            DogSignature(size: 25)
            Text(appLocalized(model.hasRequiredRecordingPermissions ? "可以开始了" : "录制前的准备"))
                .font(.appUI(size: 24, weight: .semibold)).padding(.top, 15)
            Text(note)
                .font(.appUI(size: 12.5)).foregroundStyle(EditorTheme.secondaryText)
                .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 38, alignment: .leading).padding(.top, 5)
            permissionRow(.screenRecording)
                .firstUseTourTarget("permission.screen", in: .permissions, highlight: .rounded(10))
            Rectangle().fill(EditorTheme.hairline).frame(height: 1).padding(.leading, 36)
            permissionRow(.accessibility)
                .firstUseTourTarget("permission.pointer", in: .permissions, highlight: .rounded(10))
            Button(action: nextStep) {
                label(primaryTitle, icon: nil)
            }
            .buttonStyle(PermissionActionButtonStyle(primary: true))
            .padding(.top, 14)
            .keyboardShortcut(.defaultAction)
            .firstUseTourTarget("permission.finish", in: .permissions, highlight: .rounded(10))
            .accessibilityIdentifier("welcome.permissions.next")
            HStack {
                textAction("返回", icon: .arrowLeft) { navigate(access: false) }
                Spacer()
                if !isReview && !model.hasRequiredRecordingPermissions {
                    textAction("单独录制摄像头", icon: .camera) { model.openCameraStudio() }
                }
                textAction("分步引导", icon: .info) {
                    let tour = FirstUseTourController.controller(for: .permissions)
                    presentation.showsSteps = true
                    tour.prepareReplay()
                    tour.resume()
                }
            }.padding(.top, 5)
        }
    }

    private var nextPermission: RequiredRecordingPermissionKind? {
        RequiredRecordingPermissionKind.allCases.first { !$0.isGranted(in: model) }
    }

    private var note: String {
        guard nextPermission != nil else { return appLocalized("两项权限已就绪。接下来选择录制范围。") }
        if presentation.settingsUnavailable {
            return appLocalized("未能打开系统设置。请前往「隐私与安全性」手动开启权限。")
        }
        if let active = presentation.lastSettings, !active.isGranted(in: model) {
            return String(format: appLocalized("请在「%@」中打开 %@ 的开关。若系统要求重启，请退出后重新打开。"),
                          active.settingsListName, AppIdentity.displayName)
        }
        return appLocalized("请在系统设置中允许以下两项权限。返回后会自动检查。")
    }

    private var primaryTitle: String {
        guard let nextPermission else { return appLocalized(isReview ? "重看使用引导" : "打开录制条") }
        return String(format: appLocalized("设置%@"), nextPermission.title)
    }

    private func nextStep() {
        guard !presentation.isIntroAnimating, !presentation.isOpeningProject else { return }
        if let nextPermission { request(nextPermission) }
        else if let onContinue { onContinue() }
        else { model.finishRequiredPermissionOnboarding() }
    }

    private func request(_ permission: RequiredRecordingPermissionKind) {
        focusedPermission = nil
        NSApp.keyWindow?.makeFirstResponder(nil)
        if let onOpenSettings { onOpenSettings(permission) }
        else { presentation.settingsUnavailable = !model.openRequiredPermissionSettings(permission) }
    }

    private func permissionRow(_ permission: RequiredRecordingPermissionKind) -> some View {
        let granted = permission.isGranted(in: model)
        return HStack(spacing: 12) {
            AppLineIcon(kind: permission == .screenRecording ? .display : .cursor, size: 20)
                .foregroundStyle(granted ? EditorTheme.focus : EditorTheme.bodyText).frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                Text(permission.title).font(.appUI(size: 13.5, weight: .semibold))
                Text(permission.purpose).font(.appUI(size: 12)).foregroundStyle(EditorTheme.secondaryText)
            }
            Spacer(minLength: 3)
            if granted {
                HStack(spacing: 4) {
                    AppLineIcon(kind: .check, size: 13)
                    Text(appLocalized("已允许"))
                }
                .font(.appUI(size: 12, weight: .medium))
                .foregroundStyle(EditorTheme.focus)
                .padding(.horizontal, 10).frame(height: 30)
                .background(EditorTheme.focus.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            } else {
                Button { request(permission) } label: {
                    HStack(spacing: 3) {
                        Text(appLocalized("打开设置"))
                        AppLineIcon(kind: .external, size: 12)
                    }
                    .font(.appUI(size: 12, weight: .medium))
                    .padding(.horizontal, 10).frame(height: 30)
                }
                .buttonStyle(PermissionActionButtonStyle(focused: focusedPermission == permission))
                .focused($focusedPermission, equals: permission).focusEffectDisabled()
                .accessibilityLabel(String(format: appLocalized("打开%@设置"), permission.title))
            }
        }
        .frame(height: 63)
        .animation(SpringMotion.fade, value: granted)
        .accessibilityElement(children: .contain)
    }

    private func label(
        _ title: String, icon: AppLineIcon.Kind?, detail: String? = nil, opening: Bool = false
    ) -> some View {
        HStack(spacing: 9) {
            if opening {
                ActivityRing(17, tint: presentation.openError == nil ? EditorTheme.focus : EditorTheme.onAccentFill)
            } else if let icon { AppLineIcon(kind: icon, size: 17) }
            Text(appLocalized(opening ? "正在打开项目" : title)).font(.appUI(size: 14, weight: .semibold))
                .fixedSize()
            Spacer(minLength: 0)
            if let detail, !opening {
                Text(verbatim: detail).font(.appUI(size: 12, weight: .medium))
                    .foregroundStyle(EditorTheme.secondaryText)
                    .lineLimit(1).truncationMode(.middle)
            } else if !opening {
                AppLineIcon(kind: .arrowRight, size: 15)
            }
        }
        .padding(.horizontal, 16).frame(height: 44).contentShape(Rectangle())
    }

    private func textAction(
        _ title: String, icon: AppLineIcon.Kind, opening: Bool = false, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if opening { ActivityRing(14, tint: EditorTheme.focus) }
                else { AppLineIcon(kind: icon, size: 13) }
                Text(appLocalized(opening ? "正在打开项目" : title)).font(.appUI(size: 12, weight: .medium))
            }.padding(.horizontal, 5).frame(height: 30).contentShape(Rectangle())
        }.buttonStyle(.editorToolbarPress)
    }
}

private struct PermissionActionButtonStyle: ButtonStyle {
    var primary = false
    var focused = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: PermissionOnboardingStyle.buttonRadius, style: .continuous)
        return configuration.label
            .foregroundStyle(primary ? EditorTheme.onAccentFill : EditorTheme.primaryText)
            .background(primary ? EditorTheme.accent : EditorTheme.controlWell, in: shape)
            .overlay {
                shape.fill(Color.black.opacity(configuration.isPressed ? 0.12 : hovered ? 0.06 : 0))
            }
            .overlay {
                shape.strokeBorder(EditorTheme.accent.opacity(focused ? 1 : 0), lineWidth: 2)
            }
            .contentShape(shape)
            .onHover { hovered = $0 }
            .animation(reduceMotion ? nil : SpringMotion.fade, value: hovered)
            .animation(reduceMotion ? nil : SpringMotion.fade, value: configuration.isPressed)
    }
}

@MainActor
extension AppModel {
    var permissionTourAccess: PermissionTourFlow.Access {
        PermissionTourFlow.Access(screen: hasScreenRecordingPermissionForOnboarding,
                                  accessibility: hasAccessibilityPermission)
    }
}
