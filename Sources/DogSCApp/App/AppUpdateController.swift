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
        if isChecking {
            userDriver.cancelCheck()
        } else {
            NSApp.activate(ignoringOtherApps: true)
            updater?.checkForUpdates()
        }
    }

    func previewUpdate() {
        guard canPreview else { return }
        let dialog = updateDialog
        let notes = Bundle.main.url(forResource: "UpdatePreview", withExtension: "md")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        let close: () -> Void = { [weak dialog] in dialog?.dismiss() }
        dialog.show(.init(title: "发现新版本", version: "\(AppIdentity.displayName) · \(shortVersion)",
                          notes: notes, secondary: .init("稍后", close), primary: .init("立即更新", close), showInSidebar: true))
    }

    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        guard isFormalRelease else { return }
        startIfEligible()
        updater?.automaticallyChecksForUpdates = enabled
        automaticallyChecksForUpdates = enabled
    }
}
