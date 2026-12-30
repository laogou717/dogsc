import AppKit
import Sparkle

/// Presents Sparkle's decisions without taking ownership of the install or its verification.
@MainActor
final class AppUpdateUserDriver: NSObject, SPUUserDriver, SPUUpdaterDelegate {
    let dialog: UpdateDialog
    let currentVersion: String
    private var versionLine = ""
    private var currentOffer: UpdateDialog.Reminder?
    private var requestedBuild: String?
    private var expectedBytes: UInt64 = 0
    private var receivedBytes: UInt64 = 0
    private var acceptingReleaseNotes = false
    private var checkCancellation: (() -> Void)?
    private let shouldWaitForRestart: @MainActor () -> Bool
    private var deferredInstall: Task<Void, Never>?
    private let checkStatus: (String?, Bool) -> Void
    private let permissionUI = SPUStandardUserDriver(hostBundle: .main, delegate: nil)

    init(currentVersion: String, dialog: UpdateDialog = UpdateDialog(),
         shouldWaitForRestart: @escaping @MainActor () -> Bool = { WindowCoordinator.updateRequiresWaiting },
         checkStatus: @escaping (String?, Bool) -> Void) {
        self.shouldWaitForRestart = shouldWaitForRestart
        self.currentVersion = currentVersion
        self.dialog = dialog
        self.checkStatus = checkStatus
    }

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        permissionUI.show(request, reply: reply)
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        checkCancellation = cancellation
        checkStatus("正在检查更新…", true)
    }

    func cancelCheck() {
        let cancel = checkCancellation
        checkCancellation = nil
        checkStatus(nil, false)
        cancel?()
    }

    /// A deferred update no longer has a live Sparkle reply. Recheck that
    /// exact build. If the launch check is still running, join it instead.
    func resumeSidebarDownload(on id: UUID, using updater: SPUUpdater) {
        guard updater.sessionInProgress || updater.canCheckForUpdates,
              beginSidebarCheck(on: id) else { return }
        if !updater.sessionInProgress { updater.checkForUpdates() }
    }

    func beginSidebarCheck(on id: UUID) -> Bool {
        guard dialog.page.id == id, dialog.page.title.isEmpty, let reminder = dialog.reminder else { return false }
        requestedBuild = reminder.build
        dialog.useSidebar()
        checkStatus("正在检查更新…", true)
        dialog.show(.init(title: "正在检查更新…", version: reminder.version, secondary: .init("取消") { [weak self] in
            guard let self else { return }
            requestedBuild = nil
            dialog.dismiss()
            cancelCheck()
        }, stage: .checking))
        return true
    }

    func dismissPendingAutomaticOffer() {
        guard dialog.isWaitingToPresent else { return }
        // Disabling the scheduler isn't a decision to postpone this release.
        currentOffer = nil
        dialog.choose(.secondary, on: dialog.page.id)
    }

    // An automatic check with no applicable release may never call the
    // user driver. Network failures do not invalidate a known offer.
    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        _ = reconcileNoUpdate(error)
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        guard requestedBuild != nil else { return }
        requestedBuild = nil
        checkStatus(error?.localizedDescription, false)
        dialog.dismiss()
    }

    func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState,
                         reply: @escaping (SPUUserUpdateChoice) -> Void) {
        presentOffer(item, stage: state.stage, inFront: state.userInitiated, reply: reply)
    }

    func presentOffer(_ item: SUAppcastItem, stage: SPUUserUpdateStage, inFront: Bool,
                      reply: @escaping (SPUUserUpdateChoice) -> Void) {
        checkCancellation = nil
        checkStatus(nil, false)
        let requested = requestedBuild
        requestedBuild = nil
        versionLine = "\(AppIdentity.displayName) \(currentVersion) → \(item.displayVersionString)"
        let build = item.versionString
        currentOffer = item.isInformationOnlyUpdate ? nil : .init(build: build, version: versionLine)
        if currentOffer == nil || dialog.reminder?.build != build { dialog.remember(nil) }
        if let requested {
            if requested == build, currentOffer != nil {
                // The user clicked this version. Never transfer that consent
                // to a different build published since the reminder appeared.
                if stage == .installing { showReady(toInstallAndRelaunch: reply) }
                else { reply(.install) }
                return
            }
            dialog.dismiss()
        } else if !inFront, dialog.reminder?.build == build {
            reply(.dismiss)
            return
        }
        acceptingReleaseNotes = true
        let infoURL = Self.webURL(item.infoURL)
        let primary: UpdateDialog.Action?
        if item.isInformationOnlyUpdate {
            primary = infoURL.map { url in .init("查看详情") { NSWorkspace.shared.open(url); reply(.dismiss) } }
        } else if stage == .installing {
            // A previously staged update can quit immediately on acceptance.
            primary = .init("立即更新") { [weak self] in self?.showReady(toInstallAndRelaunch: reply) }
        } else {
            primary = .init("立即更新") { reply(.install) }
        }
        let notesLink = Self.webURL(item.fullReleaseNotesURL) ?? Self.webURL(item.releaseNotesURL)
            ?? URL(string: "https://github.com/laogou717/dogsc/releases/tag/v" + item.displayVersionString)
        let textFormat = ["plain-text", "markdown"].contains(item.itemDescriptionFormat ?? "")
        // An offer is also available to people who never open the editor.
        // The rail and the panel share this one Sparkle decision.
        let display: UpdateDialog.Stage = item.isInformationOnlyUpdate ? .none : .offer
        dialog.show(.init(title: "发现新版本", version: versionLine, notes: textFormat ? item.itemDescription ?? "" : "",
                          notesLink: notesLink, secondary: .init("稍后") { [weak self] in
                              if let offer = self?.currentOffer { self?.dialog.remember(offer) }
                              self?.dialog.useSidebar()
                              reply(.dismiss)
                          }, primary: primary, stage: display),
                    inFront: inFront || requested != nil)
    }

    private static func webURL(_ url: URL?) -> URL? {
        guard let url, let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme) else { return nil }
        return url
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {
        guard acceptingReleaseNotes,
              ["text/plain", "text/markdown"].contains(downloadData.mimeType?.lowercased() ?? ""),
              let text = String(data: downloadData.data, encoding: .utf8) else { return }
        dialog.replaceNotes(text)
    }

    // The release-notes link remains available if delivery fails.
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}

    private func reconcileNoUpdate(_ error: Error) -> SPUNoUpdateFoundReason? {
        let reason = ((error as NSError).userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber)
            .flatMap { SPUNoUpdateFoundReason(rawValue: $0.int32Value) }
        if let reason, reason != .unknown { dialog.remember(nil) }
        return reason
    }

    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        checkCancellation = nil
        requestedBuild = nil
        let reason = reconcileNoUpdate(error)
        if reason == .onLatestVersion || reason == .onNewerThanLatestVersion {
            checkStatus("已是最新版本", false)
            if dialog.page.stage == .checking { dialog.dismiss() }
            acknowledgement()
        } else {
            showUpdaterError(error, acknowledgement: acknowledgement)
        }
    }

    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        requestedBuild = nil
        if let currentOffer { dialog.remember(currentOffer) }
        checkCancellation = nil
        checkStatus(nil, false)
        acceptingReleaseNotes = false
        let error = error as NSError
        let details = [error.localizedDescription, error.localizedRecoverySuggestion].compactMap { $0 }.joined(separator: "\n")
        dialog.show(.init(title: "更新提示", notes: details, primary: .init("好", acknowledgement),
                          canAcknowledgeOnClose: true, stage: dialog.usesSidebar ? .failed : .none))
    }

    // Only the local preview supplies a version without a Sparkle offer.
    func showPreviewDownload(version: String, cancellation: @escaping () -> Void) {
        versionLine = version
        showDownloadInitiated(cancellation: cancellation)
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        acceptingReleaseNotes = false
        expectedBytes = 0
        receivedBytes = 0
        dialog.show(.init(title: "正在下载更新", version: versionLine,
                          secondary: .init("取消") { [weak self] in
                              if let offer = self?.currentOffer { self?.dialog.remember(offer) }
                              cancellation()
                          }, stage: .downloading))
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        expectedBytes = expectedContentLength
        updateDownloadProgress()
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        receivedBytes += length
        updateDownloadProgress()
    }

    private func updateDownloadProgress() {
        dialog.progress = expectedBytes == 0 ? nil : min(1, Double(receivedBytes) / Double(expectedBytes))
    }

    func showDownloadDidStartExtractingUpdate() {
        acceptingReleaseNotes = false
        dialog.show(.init(title: "正在准备安装", version: versionLine, stage: .preparing))
    }

    func showExtractionReceivedProgress(_ progress: Double) {
        dialog.progress = min(1, max(0, progress))
    }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        // The initial Update action already authorizes installation. Keep
        // the reply in the driver so closing the sidebar cannot lose it.
        acceptingReleaseNotes = false
        deferredInstall?.cancel()
        deferredInstall = nil
        guard shouldWaitForRestart() else {
            install(reply)
            return
        }
        let waiting = UpdateDialog.Page(title: "等待当前任务完成后自动更新", version: versionLine, stage: .waiting)
        dialog.show(waiting)
        let id = waiting.id
        deferredInstall = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, self.dialog.page.id == id else { return }
                if self.shouldWaitForRestart() { continue }
                self.deferredInstall = nil
                self.install(reply)
                return
            }
        }
    }

    private func install(_ reply: @escaping (SPUUserUpdateChoice) -> Void) {
        dialog.show(.init(title: "正在安装更新", version: versionLine, stage: .installing))
        reply(.install)
    }

    func showInstallingUpdate(withApplicationTerminated terminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
        dialog.show(.init(title: "正在安装更新", version: versionLine,
                          primary: terminated ? nil : .init("重新尝试退出", repeatable: true, retryTerminatingApplication),
                          stage: .installing))
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        dialog.remember(nil)
        currentOffer = nil
        acknowledgement()
    }

    func showUpdateInFocus() {
        if !dialog.usesSidebar && !dialog.isWaitingToPresent { dialog.focus() }
    }

    func dismissUpdateInstallation() {
        deferredInstall?.cancel()
        deferredInstall = nil
        if checkCancellation != nil || requestedBuild != nil { checkStatus(nil, false) }
        currentOffer = nil
        requestedBuild = nil
        checkCancellation = nil
        acceptingReleaseNotes = false
        versionLine = ""
        dialog.dismiss()
        permissionUI.dismissUpdateInstallation()
    }
}
