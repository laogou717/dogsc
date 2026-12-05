import AppKit
import SwiftUI

/// Restores native title-bar behavior in the editor's custom, full-size
/// toolbar. Controls remain above this view and keep their own hit targets;
/// only otherwise-empty chrome reaches this AppKit surface.
struct EditorWindowChromeInteraction: NSViewRepresentable {
    func makeNSView(context: Context) -> EditorWindowChromeView {
        EditorWindowChromeView()
    }

    func updateNSView(
        _ nsView: EditorWindowChromeView,
        context: Context
    ) {}
}

@MainActor
final class EditorWindowChromeView: NSView {
    override var acceptsFirstResponder: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }

        if event.clickCount == 2 {
            EditorWindowTitlebarDoubleClickAction.perform(on: window)
            return
        }

        // The editor extends SwiftUI content through a transparent title bar,
        // so AppKit cannot infer a drag region from an empty SwiftUI Spacer.
        // Forward blank-chrome drags to the owning window explicitly.
        window.performDrag(with: event)
    }

}

extension Notification.Name {
    static let dogscEditorWindowWillResize = Notification.Name("cn.laogou.dogsc.editor-window.will-resize")
    static let dogscEditorWindowDidResize = Notification.Name("cn.laogou.dogsc.editor-window.did-resize")
}

/// Drives native AppKit `window.setFrame` at display VSync (60/120Hz ProMotion)
/// with real 1:1 native layout (never layer-stretching UI chrome), while
/// coordinating synchronous freeze flags so Metal, timeline, library, and
/// inspector do zero redundant work during the glide.
@MainActor
private final class EditorWindowZoomAnimator: NSObject {
    private weak var window: NSWindow?
    private var displayLink: CADisplayLink?
    private var startFrame: NSRect
    private(set) var endFrame: NSRect
    private var startTime: CFTimeInterval
    private let duration: CFTimeInterval = 0.22
    private var onComplete: (@MainActor () -> Void)?

    init(
        window: NSWindow,
        targetFrame: NSRect,
        onComplete: @escaping @MainActor () -> Void
    ) {
        self.window = window
        self.startFrame = window.frame
        self.endFrame = targetFrame
        self.startTime = CACurrentMediaTime()
        self.onComplete = onComplete
        super.init()
    }

    func start() {
        guard let view = window?.contentView else {
            finish()
            return
        }
        let link = view.displayLink(target: self, selector: #selector(step(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func retarget(to targetFrame: NSRect, onComplete: @escaping @MainActor () -> Void) {
        if let window {
            startFrame = window.frame
        }
        endFrame = targetFrame
        startTime = CACurrentMediaTime()
        self.onComplete = onComplete
    }

    func cancel() {
        displayLink?.invalidate()
        displayLink = nil
        onComplete = nil
    }

    @objc private func step(_ link: CADisplayLink) {
        guard let window else {
            cancel()
            return
        }
        let elapsed = CACurrentMediaTime() - startTime
        let progress = min(max(elapsed / duration, 0), 1)
        if progress >= 1 {
            window.setFrame(endFrame, display: false)
            finish()
            return
        }

        // Smooth cubic ease-out: immediate response on frame 0, gentle settle.
        let eased = 1 - pow(1 - progress, 3)
        let scale = max(window.backingScaleFactor, 1)
        func snap(_ value: CGFloat) -> CGFloat {
            (value * scale).rounded() / scale
        }

        let currentFrame = NSRect(
            x: snap(startFrame.origin.x + (endFrame.origin.x - startFrame.origin.x) * eased),
            y: snap(startFrame.origin.y + (endFrame.origin.y - startFrame.origin.y) * eased),
            width: snap(startFrame.width + (endFrame.width - startFrame.width) * eased),
            height: snap(startFrame.height + (endFrame.height - startFrame.height) * eased)
        )
        window.setFrame(currentFrame, display: false)
    }

    private func finish() {
        displayLink?.invalidate()
        displayLink = nil
        let completion = onComplete
        onComplete = nil
        completion?()
    }
}

/// Synchronous window-zoom coordination so AppKit views (`SharedRenderedPreviewNSView`,
/// `NativeEditorTimelineScrollView`, `EditorWindowController`) skip heavy per-tick
/// redraws and disk writes while the window animates smoothly at 60/120Hz.
@MainActor
enum EditorWindowZoomState {
    private static var activeAnimators: [ObjectIdentifier: EditorWindowZoomAnimator] = [:]
    private static var lastNonFilledFrames: [ObjectIdentifier: NSRect] = [:]

    static func isAnimating(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return activeAnimators[ObjectIdentifier(window)] != nil
    }

    static func activeTargetFrame(for window: NSWindow) -> NSRect? {
        activeAnimators[ObjectIdentifier(window)]?.endFrame
    }

    static func rememberNonFilledFrame(_ frame: NSRect, for window: NSWindow) {
        lastNonFilledFrames[ObjectIdentifier(window)] = frame
    }

    static func lastNonFilledFrame(for window: NSWindow) -> NSRect? {
        lastNonFilledFrames[ObjectIdentifier(window)]
    }

    static func animate(
        _ window: NSWindow,
        to targetFrame: NSRect,
        onComplete: @escaping @MainActor () -> Void
    ) {
        let id = ObjectIdentifier(window)
        if let existing = activeAnimators[id] {
            existing.retarget(to: targetFrame) { [weak window] in
                if let window {
                    activeAnimators.removeValue(forKey: ObjectIdentifier(window))
                }
                onComplete()
            }
            return
        }

        let animator = EditorWindowZoomAnimator(window: window, targetFrame: targetFrame) { [weak window] in
            if let window {
                activeAnimators.removeValue(forKey: ObjectIdentifier(window))
            }
            onComplete()
        }
        activeAnimators[id] = animator
        animator.start()
    }

    static func forget(_ window: NSWindow) {
        let id = ObjectIdentifier(window)
        activeAnimators.removeValue(forKey: id)?.cancel()
        lastNonFilledFrames.removeValue(forKey: id)
    }
}

@MainActor
enum EditorWindowTitlebarDoubleClickAction {
    static func isFrameFilled(_ frame: NSRect, in visibleFrame: NSRect) -> Bool {
        abs(frame.width - visibleFrame.width) <= 24 && abs(frame.height - visibleFrame.height) <= 24
    }

    static func perform(on window: NSWindow) {
        switch EditorTitlebarDoubleClickPreference.current {
        case .zoom:
            performNativeZoom(on: window)
        case .minimize:
            window.performMiniaturize(nil)
        case .none:
            break
        }
    }

    /// Runs a VSync-locked (60/120Hz) native-layout window zoom (`setFrame`)
    /// while Metal, timeline, library, and inspector stay frozen at 0 ms per
    /// tick and sharpen once on completion.
    private static func performNativeZoom(on window: NSWindow) {
        guard !window.styleMask.contains(.fullScreen) else { return }
        guard let visible = window.screen?.visibleFrame else {
            window.performZoom(nil)
            return
        }

        let referenceFrame = EditorWindowZoomState.activeTargetFrame(for: window) ?? window.frame
        let currentlyFilled = isFrameFilled(referenceFrame, in: visible)
        let targetFrame: NSRect
        if currentlyFilled {
            if let saved = EditorWindowZoomState.lastNonFilledFrame(for: window),
               !isFrameFilled(saved, in: visible) {
                targetFrame = clampedFrame(saved, inside: visible)
            } else {
                targetFrame = defaultRestoredFrame(in: visible)
            }
        } else {
            EditorWindowZoomState.rememberNonFilledFrame(referenceFrame, for: window)
            window.saveFrame(usingName: AppPreferences.editorWindowFrameAutosaveName)
            targetFrame = visible
        }

        let finalize: @MainActor () -> Void = { [weak window] in
            guard let window else { return }
            NotificationCenter.default.post(name: .dogscEditorWindowDidResize, object: window)
            let filled = window.screen.map { isFrameFilled(window.frame, in: $0.visibleFrame) } ?? false
            AppPreferences.editorWindowPrefersFilled = filled
            if !filled {
                EditorWindowZoomState.rememberNonFilledFrame(window.frame, for: window)
                window.saveFrame(usingName: AppPreferences.editorWindowFrameAutosaveName)
            }
        }

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            window.setFrame(targetFrame, display: true)
            finalize()
            return
        }

        let wasAnimating = EditorWindowZoomState.isAnimating(window)
        EditorWindowZoomState.animate(window, to: targetFrame, onComplete: finalize)
        if !wasAnimating {
            NotificationCenter.default.post(name: .dogscEditorWindowWillResize, object: window)
        }
    }

    private static func defaultRestoredFrame(in visible: NSRect) -> NSRect {
        let w = max(EditorWorkspaceLayout.minimumWindowSize.width, (visible.width * 0.82).rounded())
        let h = max(EditorWorkspaceLayout.minimumWindowSize.height, (visible.height * 0.84).rounded())
        return NSRect(
            x: (visible.midX - w / 2).rounded(),
            y: (visible.midY - h / 2).rounded(),
            width: min(w, visible.width),
            height: min(h, visible.height)
        )
    }

    private static func clampedFrame(_ frame: NSRect, inside visible: NSRect) -> NSRect {
        let w = min(max(frame.width, EditorWorkspaceLayout.minimumWindowSize.width), visible.width)
        let h = min(max(frame.height, EditorWorkspaceLayout.minimumWindowSize.height), visible.height)
        let x = min(max(frame.origin.x, visible.minX), visible.maxX - w)
        let y = min(max(frame.origin.y, visible.minY), visible.maxY - h)
        return NSRect(x: x.rounded(), y: y.rounded(), width: w.rounded(), height: h.rounded())
    }
}

private enum EditorTitlebarDoubleClickPreference {
    case zoom
    case minimize
    case none

    /// macOS currently exposes this choice in Desktop & Dock. Newer systems
    /// store an action string, while older systems expose only the legacy
    /// minimize Boolean. Read both so the custom title bar follows the same
    /// preference across OS versions instead of imposing an app-specific one.
    static var current: Self {
        let defaults = UserDefaults.standard

        if let rawAction = defaults.string(forKey: "AppleActionOnDoubleClick")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() {
            switch rawAction {
            case "minimize", "miniaturize":
                return .minimize
            case "none", "do nothing", "donothing":
                return .none
            case "maximize", "zoom", "fill":
                return .zoom
            default:
                break
            }
        }

        if defaults.object(forKey: "AppleMiniaturizeOnDoubleClick") != nil {
            return defaults.bool(forKey: "AppleMiniaturizeOnDoubleClick")
                ? .minimize
                : .zoom
        }

        // AppKit's long-standing title-bar default is zoom. This fallback is
        // used only when neither the modern nor legacy preference is present.
        return .zoom
    }
}
