import CoreGraphics
import Foundation
import OSLog
import RecorderCore
import ScreenCaptureKit

/// A granted preflight does not guarantee that replayd can identify the
/// running executable when it asks for shareable content.
enum ScreenCaptureAccessIssue: LocalizedError, Equatable {
    case replacedBuild
    case notAuthorized
    case deniedForSession

    var errorDescription: String? {
        switch self {
        case .replacedBuild:
            appLocalized("DogSC 已在运行期间更新。请打开新版，再选择录制范围。")
        case .notAuthorized:
            appLocalized("请在系统设置中允许 DogSC 录制屏幕。")
        case .deniedForSession:
            appLocalized("系统未允许本次屏幕采集。请检查屏幕录制设置，若已开启，请重新打开 DogSC。")
        }
    }
}

@MainActor
enum ScreenCaptureAccess {
    private static let log = Logger(subsystem: "cn.laogou.dogsc", category: "screen-access")

    static func content(excludingDesktopWindows: Bool, onScreenWindowsOnly: Bool) async throws -> SCShareableContent {
        try await request {
            try await SCShareableContent.excludingDesktopWindows(
                excludingDesktopWindows, onScreenWindowsOnly: onScreenWindowsOnly
            )
        }
    }

    static func recordingContent(
        for source: CaptureSource, reusing prepared: SCShareableContent? = nil
    ) async throws -> SCShareableContent? {
        guard source.capturesDesktop else { return nil }
        guard !RunningAppBuild.current.checkForReplacement() else { throw ScreenCaptureAccessIssue.replacedBuild }
        let running = source == .window ? [] : SkydiveOverlay.runningProcessIDs
        // Normally reuse preflight. A launch while initializing the camera or
        // writers needs a fresh exclusion before the very first video frame.
        if let prepared, running.isEmpty || running.isSubset(of: SkydiveOverlay.processIDs(in: prepared.applications)) {
            return prepared
        }
        // A hidden Skydive has no entry in the on-screen catalog. Include it
        // before its first action, as well as selected windows on other Spaces.
        let needsHiddenWindows = source == .window || !running.isEmpty
        return try await content(excludingDesktopWindows: false, onScreenWindowsOnly: !needsHiddenWindows)
    }

    static func accessIssue(for error: any Error, build: RunningAppBuild = .current,
                            preflight: () -> Bool = { CGPreflightScreenCaptureAccess() }) -> ScreenCaptureAccessIssue? {
        let failure = error as NSError
        guard failure.domain == SCStreamError.errorDomain else { return nil }
        if build.checkForReplacement() { return .replacedBuild }
        guard failure.code == SCStreamError.Code.userDeclined.rawValue else { return nil }
        return preflight() ? .deniedForSession : .notAuthorized
    }

    /// Retry only a lost service connection, once, before any writer starts.
    /// A privacy denial must never cause another authorization request.
    static func request<Value>(
        build: RunningAppBuild = .current,
        preflight: () -> Bool = { CGPreflightScreenCaptureAccess() },
        load: @MainActor () async throws -> Value
    ) async throws -> Value {
        var retried = false
        while true {
            try Task.checkCancellation()
            guard !build.wasReplaced else { throw ScreenCaptureAccessIssue.replacedBuild }
            do {
                let result = try await load()
                try Task.checkCancellation()
                guard !build.wasReplaced else { throw ScreenCaptureAccessIssue.replacedBuild }
                return result
            } catch {
                try Task.checkCancellation()
                let failure = error as NSError
                guard failure.domain == SCStreamError.errorDomain else { throw error }
                let allowed = preflight()
                log.error("shareable content failed code=\(failure.code) preflight=\(allowed) retried=\(retried)")
                if let issue = accessIssue(for: error, build: build, preflight: { allowed }) { throw issue }
                switch SCStreamError.Code(rawValue: failure.code) {
                case .failedApplicationConnectionInvalid, .failedApplicationConnectionInterrupted:
                    guard allowed, !retried else { throw error }
                    retried = true
                    try await Task.sleep(for: .milliseconds(150))
                default:
                    throw error
                }
            }
        }
    }
}
