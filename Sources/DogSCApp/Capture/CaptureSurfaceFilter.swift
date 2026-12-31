import AppKit
import OSLog
import RecorderCore
import ScreenCaptureKit

let captureSurfaceFilterLogger = Logger(subsystem: "cn.laogou.dogsc", category: "capture-filter")

enum SkydiveOverlay {
    static let bundleIdentifier = "com.openai.sky.dive"

    static func ownsSurface(_ identifier: String?) -> Bool {
        identifier == bundleIdentifier || identifier == "com.openai.sky.dive.agent"
    }

    static func processIDs(in applications: [SCRunningApplication]) -> Set<pid_t> {
        Set(applications.compactMap { ownsSurface($0.bundleIdentifier) ? $0.processID : nil })
    }

    @MainActor static var runningProcessIDs: Set<pid_t> {
        Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).map(\.processIdentifier))
    }
}

struct CaptureSurfaceSelection: Equatable {
    var editorWindowIDs: Set<CGWindowID> = []
    var skydiveProcessIDs: Set<pid_t> = []

    func needsRefresh(editorWindows: Set<CGWindowID>, runningSkydive: Set<pid_t>) -> Bool {
        editorWindowIDs != editorWindows || !runningSkydive.isSubset(of: skydiveProcessIDs)
    }
}

@MainActor
struct CaptureSurfaceFilter {
    let filter: SCContentFilter
    let selection: CaptureSurfaceSelection

    init(content: SCShareableContent, display: SCDisplay, configuration: CaptureConfiguration) {
        let excludedApplications = content.applications.filter { app in
            app.processID == getpid()
                || (configuration.hidesDock && app.bundleIdentifier == "com.apple.dock")
                || SkydiveOverlay.ownsSurface(app.bundleIdentifier)
        }

        let editorWindows = content.windows.filter {
            $0.owningApplication?.processID == getpid()
                && CaptureEditorWindows.shared.includes($0.windowID)
        }
        selection = CaptureSurfaceSelection(
            editorWindowIDs: Set(editorWindows.map(\.windowID)),
            skydiveProcessIDs: SkydiveOverlay.processIDs(in: excludedApplications)
        )
        var exceptingWindows = editorWindows
        if configuration.hidesDesktopFiles {
            let desktopIDs = Self.finderDesktopWindowIDs()
            exceptingWindows.append(contentsOf: content.windows.filter {
                desktopIDs.contains($0.windowID)
            })
        }

        filter = SCContentFilter(
            display: display,
            excludingApplications: excludedApplications,
            exceptingWindows: exceptingWindows
        )
        let filterStyle = filter.style.rawValue
        let contentSize = filter.contentRect.size
        let editorCount = selection.editorWindowIDs.count
        captureSurfaceFilterLogger.notice(
            "filter prepared: requested=\(configuration.source.rawValue, privacy: .public), style=\(filterStyle), display=\(display.displayID), editorExceptions=\(editorCount), width=\(contentSize.width), height=\(contentSize.height)"
        )
    }

    private static func finderDesktopWindowIDs() -> Set<CGWindowID> {
        guard let descriptions = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly], kCGNullWindowID
        ) as? [[String: Any]] else { return [] }
        return Set(descriptions.compactMap { description in
            let ownerPID = (description[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            let bundleIdentifier = NSRunningApplication(processIdentifier: ownerPID)?.bundleIdentifier
            let layer = (description[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard bundleIdentifier == "com.apple.finder", layer < 0,
                  let number = description[kCGWindowNumber as String] as? NSNumber else { return nil }
            return CGWindowID(number.uint32Value)
        })
    }
}
