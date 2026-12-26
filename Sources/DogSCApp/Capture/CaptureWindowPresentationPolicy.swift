import AppKit
import RecorderCore

enum CaptureWindowPresentationRole: Equatable {
    case selectionOverlay
    case recordingGuideOverlay
    case recorderPanel(phase: AppPhase, selectionActive: Bool)
    case recorderMemo
}

/// The only owner of capture-window level arithmetic. Selection and recording
/// guides share one overlay band. Display/window/area selection hides the
/// setup bar; preparation, recording and device setup keep controls above it.
enum CaptureWindowLevelPolicy {
    private static let overlayLevel = NSWindow.Level(
        rawValue: NSWindow.Level.floating.rawValue + 1
    )
    private static let activeRecorderLevel = NSWindow.Level(
        rawValue: NSWindow.Level.floating.rawValue + 2
    )

    /// A settings card can cover idle capture tools, but the countdown and
    /// recording controls must remain reachable. Ignore unrelated utility panels.
    @MainActor
    static func settingsLevel(among windows: [NSWindow]) -> NSWindow.Level {
        let hasFloatingTool = windows.contains { window in
            guard window.isVisible, window.level == .floating else { return false }
            return window.identifier == recorderMainWindowIdentifier
                || window.identifier == RecorderEditorShortcut.identifier
                || window.identifier == cameraPreviewWindowIdentifier
                || window.identifier == RecordingCompletionWindowController.windowIdentifier
        }
        return hasFloatingTool ? overlayLevel : .normal
    }

    static func level(for role: CaptureWindowPresentationRole) -> NSWindow.Level {
        switch role {
        case .recorderMemo:
            NSWindow.Level(rawValue: activeRecorderLevel.rawValue + 1)
        case .selectionOverlay, .recordingGuideOverlay:
            overlayLevel
        case let .recorderPanel(phase, selectionActive):
            switch phase {
            case .setup where selectionActive:
                activeRecorderLevel
            case .preparing, .recording:
                activeRecorderLevel
            case .setup, .finishing, .editor, .recordingComplete:
                .floating
            }
        }
    }
}

enum CaptureOverlayScreenPolicy {
    static func localCutout(targetFrame: CGRect?, screenFrame: CGRect) -> CGRect? {
        guard let targetFrame, !targetFrame.isNull, !targetFrame.isInfinite,
              !targetFrame.isEmpty,
              targetFrame.minX.isFinite, targetFrame.minY.isFinite,
              targetFrame.width.isFinite, targetFrame.height.isFinite else { return nil }
        let intersection = targetFrame.intersection(screenFrame)
        // Match the mask's minimum visible cutout. A screen without a hole
        // must never become a solid recording dimmer.
        guard !intersection.isNull, !intersection.isInfinite,
              intersection.width > 1, intersection.height > 1 else { return nil }
        return intersection.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY)
    }

    static func keyScreenIndex(
        pointer: CGPoint,
        screenFrames: [CGRect]
    ) -> Int? {
        screenFrames.firstIndex(where: { $0.contains(pointer) })
            ?? screenFrames.indices.first
    }

    static func largestIntersectionIndex(
        targetFrame: CGRect,
        screenFrames: [CGRect]
    ) -> Int? {
        var bestIndex: Int?
        var bestArea: CGFloat = 0
        for index in screenFrames.indices {
            let intersection = targetFrame.intersection(screenFrames[index])
            guard !intersection.isNull, !intersection.isEmpty else { continue }
            let area = intersection.width * intersection.height
            if area > bestArea {
                bestArea = area
                bestIndex = index
            }
        }
        return bestIndex
    }
}

/// Geometry for the device card that belongs to the recorder bar. The card is
/// centred on the complete recorder bar and attached above/below it. Anchoring
/// to the individual source button made Display and Device cards visibly drift
/// left because those buttons live at the bar's leading edge.
enum CaptureSelectionCardPlacement {
    static let edgeInset: CGFloat = 16
    static let attachmentGap: CGFloat = 12

    static func globalCenter(
        anchorFrame: CGRect?,
        cardSize: CGSize,
        visibleFrame: CGRect
    ) -> CGPoint {
        let safeFrame = visibleFrame.insetBy(dx: edgeInset, dy: edgeInset)
        guard let anchorFrame, !anchorFrame.isNull, !anchorFrame.isEmpty else {
            return CGPoint(x: visibleFrame.midX, y: visibleFrame.midY)
        }

        let halfWidth = cardSize.width / 2
        let halfHeight = cardSize.height / 2
        let minCenterX = safeFrame.minX + halfWidth
        let maxCenterX = safeFrame.maxX - halfWidth
        let centerX = clamp(
            anchorFrame.midX,
            lower: minCenterX,
            upper: maxCenterX
        )

        let belowY = anchorFrame.minY - attachmentGap - halfHeight
        let aboveY = anchorFrame.maxY + attachmentGap + halfHeight
        let minCenterY = safeFrame.minY + halfHeight
        let maxCenterY = safeFrame.maxY - halfHeight

        let centerY: CGFloat
        if belowY >= minCenterY {
            centerY = belowY
        } else if aboveY <= maxCenterY {
            centerY = aboveY
        } else {
            centerY = clamp(
                belowY,
                lower: minCenterY,
                upper: maxCenterY
            )
        }
        return CGPoint(x: centerX, y: centerY)
    }

    /// Use only the footprint of the device picker, including when many
    /// devices are connected or the bar sits halfway down a small display.
    static func deviceFrame(count: Int, anchor: CGRect?, visible: CGRect) -> CGRect {
        let safe = visible.insetBy(dx: edgeInset, dy: edgeInset)
        let room = anchor.map { max($0.minY - safe.minY, safe.maxY - $0.maxY) - attachmentGap } ?? safe.height
        let list = count == 0 ? 80 : CGFloat(min(count, 4)) * 46
        let height = min(safe.height, 114 + list, max(160, room))
        let size = CGSize(width: min(358, safe.width), height: height)
        let center = globalCenter(anchorFrame: anchor, cardSize: size, visibleFrame: visible)
        return CGRect(x: round(center.x - size.width / 2), y: round(center.y - size.height / 2),
                      width: size.width, height: size.height)
    }

    private static func clamp(
        _ value: CGFloat,
        lower: CGFloat,
        upper: CGFloat
    ) -> CGFloat {
        guard lower <= upper else { return (lower + upper) / 2 }
        return min(max(value, lower), upper)
    }
}

enum RecorderCaptureSourceAccessibilityID {
    static let display = "recorder.capture-source.display"
    static let window = "recorder.capture-source.window"
    static let area = "recorder.capture-source.area"
    static let device = "recorder.capture-source.device"

    static func value(for source: CaptureSource) -> String {
        switch source {
        case .display: display
        case .window: window
        case .area: area
        case .device: device
        case .cameraOnly: "recorder.capture-source.camera"
        }
    }
}

@MainActor
enum RecorderCaptureSourceAnchorResolver {
    static var recorderWindow: NSWindow? {
        NSApplication.shared.windows.first {
            $0.identifier == recorderMainWindowIdentifier
        }
    }

    static var recorderFrame: CGRect? {
        guard let frame = recorderWindow?.frame,
              !frame.isNull,
              !frame.isEmpty else { return nil }
        return frame
    }
}

let cameraPreviewWindowIdentifier = NSUserInterfaceItemIdentifier(
    "cn.laogou.dogsc.camera-preview"
)
