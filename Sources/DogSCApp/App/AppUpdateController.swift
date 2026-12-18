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

    @Published private(set) var isReady = false
    @Published private(set) var automaticallyChecksForUpdates = false

    @Published private(set) var statusMessage: String?
    @Published private(set) var isChecking = false

    private var updater: SPUUpdater?
    let updateDialog = UpdateDialog()
    private lazy var userDriver = AppUpdateUserDriver(currentVersion: shortVersion, dialog: updateDialog) { [weak self] status, checking in
        self?.statusMessage = status
        self?.isChecking = checking
    }
    private var shortVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }
    var canPreview: Bool { Bundle.main.bundleIdentifier == "cn.laogou.dogsc.dev" }
    private var didStart = false

    private init() {}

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
                ? "每天自动检查 GitHub Release；发现新版后可直接下载、替换并重新打开。"
                : "自动检查已关闭；仍可随时手动检查并直接安装新版。"
        }
        return "开发版不会替换正式版；发布后的 DogSC 才会连接 GitHub 更新源。"
    }

    func startIfEligible() {
        guard !didStart else { return }
        didStart = true
        guard isFormalRelease else { return }

        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: userDriver, delegate: nil)
        do {
            try updater.start()
            self.updater = updater
            automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
            isReady = true
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func checkForUpdates() {
        guard isFormalRelease else { return }
        startIfEligible()
        if !updateDialog.page.title.isEmpty {
            updateDialog.focus()
        } else if isChecking {
            userDriver.cancelCheck()
        } else {
            NSApp.activate(ignoringOtherApps: true)
            updater?.checkForUpdates()
        }
    }

    // Dev drives the same presentation callbacks as Sparkle, with no
    // updater, network request, file replacement or application relaunch.
    private var previewTask: Task<Void, Never>?
    private var previewVersion: String {
        "\(AppIdentity.displayName) · \(shortVersion) · \(appLocalized("演示，不会安装或重启"))"
    }

    func openSidebarUpdate(on id: UUID) {
        let page = updateDialog.page
        guard id == page.id else { return }
        switch page.stage {
        case .none:
            guard canPreview, page.title.isEmpty else { return }
            updateDialog.useSidebar()
            beginPreviewDownload()
        case .offer, .complete, .failed:
            guard page.primary != nil else { return }
            updateDialog.useSidebar()
            updateDialog.choose(.primary, on: id)
        case .downloading, .preparing, .waiting, .installing:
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
    }
}
