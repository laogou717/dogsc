import AppKit
import Combine
import Sparkle

/// Owns the single Sparkle session for the installed application bundle.
///
/// Local development deliberately uses a different bundle identifier. It may
/// render the update controls for visual review, but it must never replace
/// `DogSC Dev.app` with a formal `DogSC.app` release.
@MainActor
final class AppUpdateController: ObservableObject {
    static let shared = AppUpdateController()

    static let formalBundleIdentifier = "cn.laogou.dogsc"

    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var automaticallyChecksForUpdates = false

    @Published private var statusMessage: String?
    @Published private(set) var isChecking = false

    private var updater: SPUUpdater?
    let updateDialog: UpdateDialog
    private lazy var userDriver = AppUpdateUserDriver(currentVersion: shortVersion, dialog: updateDialog) { [weak self] status, checking in
        self?.statusMessage = status
        self?.isChecking = checking
    }
    private var shortVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }
    var canPreview: Bool { Bundle.main.bundleIdentifier == "cn.laogou.dogsc.dev" }
    private var didStart = false

    private init() {
        updateDialog = UpdateDialog(
            preferences: Bundle.main.bundleIdentifier == Self.formalBundleIdentifier ? .standard : nil,
            installedBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        )
    }

    var isFormalRelease: Bool {
        Bundle.main.bundleIdentifier == Self.formalBundleIdentifier
    }

    var currentVersionDescription: String {
        let build = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleVersion"
        ) as? String ?? "—"
        return String(format: appLocalized("%@（%@）"), shortVersion, build)
    }

    var availabilityDescription: String {
        if isFormalRelease {
            return automaticallyChecksForUpdates
                ? "启动时检查更新，持续运行时每天检查一次。发现新版会提示你，确认后才下载。"
                : "自动检查已关闭，仍可手动检查更新。"
        }
        return "开发版不检查更新"
    }

    var checkDetail: String? {
        if canPreview { return "开发版仅预览，不会安装更新" }
        if !updateDialog.page.title.isEmpty { return updateDialog.page.title }
        if updater != nil, !canCheckForUpdates {
            return "正在检查更新…"
        }
        return statusMessage
    }

    static func startUpdateCycle(_ updater: SPUUpdater) throws {
        try updater.start()
        // Sparkle schedules its first timer on the next run loop. Start the
        // launch check here so it shares that cycle, even after a recent check.
        if updater.automaticallyChecksForUpdates {
            updater.checkForUpdatesInBackground()
        }
    }

    func startIfEligible() {
        guard !didStart else { return }
        didStart = true
        guard isFormalRelease else { return }

        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: userDriver, delegate: userDriver)
        do {
            try Self.startUpdateCycle(updater)
            self.updater = updater
            automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
            updater.publisher(for: \.canCheckForUpdates)
                .removeDuplicates()
                .assign(to: &$canCheckForUpdates)
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func checkForUpdates() {
        guard isFormalRelease else { return }
        startIfEligible()
        if updateDialog.page.stage == .checking {
            updateDialog.choose(.secondary, on: updateDialog.page.id)
        } else if !updateDialog.page.title.isEmpty {
            updateDialog.focus()
        } else if isChecking {
            userDriver.cancelCheck()
        } else if let updater, updater.canCheckForUpdates {
            NSApp.activate(ignoringOtherApps: true)
            updater.checkForUpdates()
        }
    }

    // Dev drives the same presentation callbacks as Sparkle, with no
    // updater, network request, file replacement or application relaunch.
    private var previewTask: Task<Void, Never>?
    private var previewVersion: String {
        "\(AppIdentity.displayName) · \(shortVersion) · \(appLocalized("演示，不会安装或重启"))"
    }

    func openSidebarUpdate(on id: UUID) {
        let page = updateDialog.sidebarPage
        guard id == page.id else { return }
        if updateDialog.page.title.isEmpty, let updater, updateDialog.reminder != nil {
            userDriver.resumeSidebarDownload(on: id, using: updater)
            return
        }
        switch page.stage {
        case .none:
            guard canPreview, page.title.isEmpty else { return }
            updateDialog.useSidebar()
            beginPreviewDownload()
        case .offer, .complete, .failed:
            guard page.primary != nil else { return }
            updateDialog.useSidebar()
            updateDialog.choose(.primary, on: id)
        case .checking, .downloading, .preparing, .waiting, .installing:
            break
        }
    }

    func previewUpdate() {
        guard canPreview else { return }
        guard updateDialog.page.title.isEmpty else { updateDialog.focus(); return }
        let notes = Bundle.main.url(forResource: "UpdatePreview", withExtension: "md")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        updateDialog.show(.init(title: "发现新版本", version: previewVersion, notes: notes,
            secondary: .init("稍后") { [weak self] in self?.endPreview() },
            primary: .init("立即更新") { [weak self] in self?.beginPreviewDownload() }, stage: .offer))
    }

    private func endPreview() {
        previewTask?.cancel()
        previewTask = nil
        updateDialog.dismiss()
    }

    private func beginPreviewDownload() {
        guard canPreview else { return }
        previewTask?.cancel()
        userDriver.showPreviewDownload(version: previewVersion) { [weak self] in self?.endPreview() }
        userDriver.showDownloadDidReceiveExpectedContentLength(100)
        previewTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                for _ in 1...50 {
                    try await Task.sleep(for: .milliseconds(74))
                    userDriver.showDownloadDidReceiveData(ofLength: 2)
                }
                try await Task.sleep(for: .milliseconds(250))
                userDriver.showDownloadDidStartExtractingUpdate()
                for step in 1...20 {
                    try await Task.sleep(for: .milliseconds(55))
                    userDriver.showExtractionReceivedProgress(Double(step) / 20)
                }
                userDriver.showReady { [weak self] choice in
                    guard let self else { return }
                    if choice == .install { self.previewInstall() }
                    else { self.endPreview() }
                }
            } catch { /* Download cancelled. */ }
        }
    }

    private func previewInstall() {
        guard canPreview else { return }
        userDriver.showInstallingUpdate(withApplicationTerminated: true) {}
        previewTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(950))
                guard let self else { return }
                updateDialog.show(.init(title: "更新完成", version: previewVersion,
                    notes: appLocalized("演示已结束，当前版本保持不变。"),
                    primary: .init("完成") { [weak self] in self?.endPreview() }, canAcknowledgeOnClose: true, stage: .complete))
                try await Task.sleep(for: .seconds(2))
                endPreview()
            } catch { /* Dismissed early. */ }
        }
    }

    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        guard isFormalRelease else { return }
        startIfEligible()
        updater?.automaticallyChecksForUpdates = enabled
        automaticallyChecksForUpdates = enabled
        if !enabled, updateDialog.isWaitingToPresent {
            userDriver.dismissPendingAutomaticOffer()
        }
    }
}
