import AppKit
import Sparkle

/// Presents Sparkle's decisions without taking ownership of the install or its verification.
@MainActor
final class AppUpdateUserDriver: NSObject, SPUUserDriver {
    let dialog: UpdateDialog
    let currentVersion: String
    private var versionLine = ""
    private var expectedBytes: UInt64 = 0
    private var receivedBytes: UInt64 = 0
    private var acceptingReleaseNotes = false
    private var checkCancellation: (() -> Void)?
    private let checkStatus: (String?, Bool) -> Void
    private let permissionUI = SPUStandardUserDriver(hostBundle: .main, delegate: nil)

    init(currentVersion: String, dialog: UpdateDialog = UpdateDialog(), checkStatus: @escaping (String?, Bool) -> Void) {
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

    func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState,
                         reply: @escaping (SPUUserUpdateChoice) -> Void) {
        presentOffer(item, stage: state.stage, inFront: state.userInitiated, reply: reply)
    }

    func presentOffer(_ item: SUAppcastItem, stage: SPUUserUpdateStage, inFront: Bool,
                      reply: @escaping (SPUUserUpdateChoice) -> Void) {
        checkCancellation = nil
        checkStatus(nil, false)
        acceptingReleaseNotes = true
        versionLine = "\(AppIdentity.displayName) \(currentVersion) → \(item.displayVersionString)"
        let installTitle = stage == .installing ? "安装并重新启动" : "立即更新"
        let infoURL = Self.webURL(item.infoURL)
        let primary: UpdateDialog.Action?
        if item.isInformationOnlyUpdate {
            primary = infoURL.map { url in .init("查看详情") { NSWorkspace.shared.open(url); reply(.dismiss) } }
        } else {
            primary = .init(installTitle) { reply(.install) }
        }
        let notesLink = Self.webURL(item.fullReleaseNotesURL) ?? Self.webURL(item.releaseNotesURL)
            ?? URL(string: "https://github.com/laogou717/dogsc/releases/tag/v" + item.displayVersionString)
        let textFormat = ["plain-text", "markdown"].contains(item.itemDescriptionFormat ?? "")
        // An automatic offer must stay quiet until explicitly opened in
        // Settings. Information-only releases have no download action.
        let display: UpdateDialog.Stage = item.isInformationOnlyUpdate ? .none :
            (stage == .installing ? .ready : .offer)
        if !inFront && display != .none { dialog.useSidebar() }
        dialog.show(.init(title: "发现新版本", version: versionLine, notes: textFormat ? item.itemDescription ?? "" : "",
                          notesLink: notesLink, secondary: .init("稍后") { reply(.dismiss) }, primary: primary, stage: display),
                    inFront: inFront)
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

    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        checkCancellation = nil
        let error = error as NSError
        let reason = (error.userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber)
            .flatMap { SPUNoUpdateFoundReason(rawValue: $0.int32Value) }
        if reason == .onLatestVersion || reason == .onNewerThanLatestVersion {
            checkStatus("已是最新版本", false)
            acknowledgement()
        } else {
            showUpdaterError(error, acknowledgement: acknowledgement)
        }
    }

    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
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
                          secondary: .init("取消", cancellation), stage: .downloading))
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
        dialog.show(.init(title: "更新已就绪", version: versionLine,
                          notes: appLocalized("下载已完成，可以安装更新了。"),
                          secondary: .init("稍后") { reply(.dismiss) },
                          primary: .init("安装并重新启动") { reply(.install) }, stage: .ready))
    }

    func showInstallingUpdate(withApplicationTerminated terminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
        dialog.show(.init(title: "正在安装更新", version: versionLine,
                          primary: terminated ? nil : .init("重新尝试退出", repeatable: true, retryTerminatingApplication),
                          stage: .installing))
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        acknowledgement()
    }

    func showUpdateInFocus() {
        if !dialog.usesSidebar { dialog.focus() }
    }

    func dismissUpdateInstallation() {
        if checkCancellation != nil { checkStatus(nil, false) }
        checkCancellation = nil
        acceptingReleaseNotes = false
        versionLine = ""
        dialog.dismiss()
        permissionUI.dismissUpdateInstallation()
    }
}
