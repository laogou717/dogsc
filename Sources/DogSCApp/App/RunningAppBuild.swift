import AppKit
import Darwin
import Security

/// Launch Services continues to report the original bundle URL even when
/// the executable mapped by a running process has been unlinked.
@MainActor
final class RunningAppBuild {
    static let current = RunningAppBuild(executableURL: Bundle.main.executableURL)

    private struct ExecutableIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        init?(_ path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
        }
    }

    private let path: String?
    private let original: ExecutableIdentity?
    private var monitor: (any DispatchSourceFileSystemObject)?
    private(set) var wasReplaced = false

    init(executableURL: URL?) {
        path = executableURL?.path
        original = path.flatMap(ExecutableIdentity.init)
    }

    /// File pickers use the cached flag. A new screen capture checks again
    /// synchronously so a missed or delayed directory event cannot start a take.
    @discardableResult
    func checkForReplacement() -> Bool {
        guard !wasReplaced, let path, let original else { return wasReplaced }
        if ExecutableIdentity(path) != original {
            wasReplaced = true
            monitor?.cancel()
            monitor = nil
        }
        return wasReplaced
    }

    func startMonitoring() {
        guard Bundle.main.bundleIdentifier == "cn.laogou.dogsc.dev",
              original != nil, monitor == nil, !wasReplaced else { return }
        let directory = Bundle.main.bundleURL.deletingLastPathComponent().path
        let descriptor = Darwin.open(directory, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete, .revoke], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { _ = self?.checkForReplacement() }
        }
        source.setCancelHandler { Darwin.close(descriptor) }
        monitor = source
        source.resume()
        checkForReplacement()
    }

    /// Two development processes can have identical bundle IDs and URLs.
    /// Resolve the *running* code before choosing a process to activate.
    private static func runningBundleURL(pid: pid_t) -> URL? {
        var guest: SecCode?
        var code: SecStaticCode?
        var path: CFURL?
        let attributes = [kSecGuestAttributePid as String: pid] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess, let guest,
              SecCodeCopyStaticCode(guest, [], &code) == errSecSuccess, let code,
              SecCodeCopyPath(code, [], &path) == errSecSuccess else { return nil }
        return path as URL?
    }

    /// Only invoked by an explicit recovery button. A second old process
    /// must not receive an activation intended for the installed build.
    func openReplacement() async throws {
        guard checkForReplacement(), let id = Bundle.main.bundleIdentifier,
              let path, ExecutableIdentity(path) != nil else { throw CocoaError(.fileNoSuchFile) }
        let url = Bundle.main.bundleURL.standardizedFileURL
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: id)
            where app.processIdentifier != getpid() && app.bundleURL?.standardizedFileURL == url {
            guard Self.runningBundleURL(pid: app.processIdentifier)?.standardizedFileURL == url else { continue }
            if app.isHidden { app.unhide() }
            if app.activate(options: .activateAllWindows) { return }
            throw CocoaError(.executableNotLoadable)
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = true
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }
}
