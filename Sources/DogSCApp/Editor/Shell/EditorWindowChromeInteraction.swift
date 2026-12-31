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
    private var pendingDrag: NSEvent?

    override var acceptsFirstResponder: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        pendingDrag = nil
        guard let window else { return }

        if event.clickCount == 2 {
            EditorWindowTitlebarDoubleClickAction.perform(on: window)
            return
        }

        pendingDrag = event
    }

    override func mouseDragged(with event: NSEvent) {
        guard let down = pendingDrag, let window, down.window === window else { return }
        // A small wobble while activating the editor is still a click.
        // Hand off the original press once, preserving native Space dragging.
        let start = down.locationInWindow
        let point = event.locationInWindow
        guard hypot(point.x - start.x, point.y - start.y) >= 3 else { return }
        pendingDrag = nil
        window.performDrag(with: down)
    }

    override func mouseUp(with event: NSEvent) {
        pendingDrag = nil
    }
}

/// AppKit drives the actual resize and emits the same live-resize events as
/// a drag. Retain only the destination and the last user-sized rectangle.
@MainActor
enum EditorWindowZoomState {
    private static let restoreFrames = NSMapTable<NSWindow, NSValue>.weakToStrongObjects()
    private static let targets = NSMapTable<NSWindow, NSValue>.weakToStrongObjects()

    static func activeTargetFrame(for window: NSWindow) -> NSRect? {
        targets.object(forKey: window)?.rectValue
    }

    static func rememberNonFilledFrame(_ frame: NSRect, for window: NSWindow) {
        restoreFrames.setObject(NSValue(rect: frame), forKey: window)
    }

    static func lastNonFilledFrame(for window: NSWindow) -> NSRect? {
        restoreFrames.object(forKey: window)?.rectValue
    }

    static func resize(_ window: NSWindow, to target: NSRect) {
        guard activeTargetFrame(for: window) == nil else { return }
        guard window.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            window.setFrame(target, display: true)
            return
        }

        // setFrame(... animate: true) enters a nested event loop. It can
        // keep the window moving while starving the editor clock and input
        // for the entire zoom. Animate the actual frame on the normal loop.
        targets.setObject(NSValue(rect: target), forKey: window)
        NSAnimationContext.runAnimationGroup { animation in
            animation.duration = 0.275
            animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.42, 0.04, 0.34, 1)
            window.animator().setFrame(target, display: true)
        } completionHandler: { [weak window] in
            MainActor.assumeIsolated {
                if let window { targets.removeObject(forKey: window) }
            }
        }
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

    /// Keep the editor in its current Space. Use an explicit restore rect
    /// because editors often open already filling the entire work area.
    static func performNativeZoom(on window: NSWindow) {
        guard !window.styleMask.contains(.fullScreen) else { return }
        guard let visible = window.screen?.visibleFrame else {
            window.performZoom(nil)
            return
        }

        guard EditorWindowZoomState.activeTargetFrame(for: window) == nil else { return }
        let referenceFrame = window.frame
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
            // Manual moves and resizes have normally saved this already.
            // Avoid invalidating preference observers as zoom starts.
            if EditorWindowZoomState.lastNonFilledFrame(for: window) != referenceFrame {
                EditorWindowZoomState.rememberNonFilledFrame(referenceFrame, for: window)
                window.saveFrame(usingName: AppPreferences.editorWindowFrameAutosaveName)
            }
            targetFrame = visible
        }

        EditorWindowZoomState.resize(window, to: targetFrame)
        // Animated resizes persist the actual final frame in the window
        // delegate. Reduced motion takes the direct path without a live resize.
        if EditorWindowZoomState.activeTargetFrame(for: window) == nil {
            let filled = isFrameFilled(window.frame, in: visible)
            if AppPreferences.editorWindowPrefersFilled != filled { AppPreferences.editorWindowPrefersFilled = filled }
        }
    }

    private static func defaultRestoredFrame(in visible: NSRect) -> NSRect {
        let w = min(visible.width, max(EditorWorkspaceLayout.minimumWindowSize.width, (visible.width * 0.82).rounded()))
        let h = min(visible.height, max(EditorWorkspaceLayout.minimumWindowSize.height, (visible.height * 0.84).rounded()))
        return NSRect(
            x: (visible.midX - w / 2).rounded(),
            y: (visible.midY - h / 2).rounded(),
            width: w,
            height: h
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

/// Mono's group has an 80 pt slot, independent of the system traffic-light
/// spacing. All three actions still go through the owning editor window.
struct EditorWindowButtons: View {
    let window: () -> NSWindow?
    @Environment(\.controlActiveState) private var active
    @State private var hot = false

    var body: some View {
        HStack(spacing: 0) {
            dot(.close, "关闭窗口") { window()?.performClose(nil) }
            dot(.minimize, "最小化") { window()?.performMiniaturize(nil) }
            dot(.zoom, "切换全屏") {
                guard let window = window() else { return }
                if NSEvent.modifierFlags.contains(.option), !window.styleMask.contains(.fullScreen) {
                    EditorWindowTitlebarDoubleClickAction.performNativeZoom(on: window)
                } else {
                    window.toggleFullScreen(nil)
                }
            }
        }
        .contentShape(Rectangle())
        .onHover { hot = $0 }
        .animation(SpringMotion.fade, value: hot)
        .frame(width: 80, height: 32)
    }

    // Mono's window marks use a 20-unit grid, including the two split arrows.
    private enum WindowMark: Shape {
        case close, minimize, zoom

        func path(in rect: CGRect) -> Path {
            var path = Path()
            func stroke(_ x: CGFloat, _ y: CGFloat, _ endX: CGFloat, _ endY: CGFloat) {
                path.move(to: CGPoint(x: x, y: y))
                path.addLine(to: CGPoint(x: endX, y: endY))
            }
            switch self {
            case .close:
                stroke(4.3, 4.3, 15.7, 15.7)
                stroke(15.7, 4.3, 4.3, 15.7)
            case .minimize:
                stroke(3.2, 10, 16.8, 10)
            case .zoom:
                for sign: CGFloat in [-1, 1] {
                    let x = 10 + sign * 6.7
                    let y = 10 + sign * 1.7
                    stroke(x, x, y, y)
                    stroke(x, y, x, x)
                    path.addLine(to: CGPoint(x: y, y: x))
                }
            }
            return path.applying(CGAffineTransform(scaleX: rect.width / 20, y: rect.height / 20))
        }
    }

    private func dot(_ symbol: WindowMark, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Circle()
                .fill(hot ? EditorTheme.accent : EditorTheme.primaryText.opacity(active == .inactive ? 0.13 : 0.255))
                .overlay { Circle().strokeBorder(EditorTheme.hairline, lineWidth: 0.5) }
                .frame(width: 13, height: 13)
                .overlay {
                    symbol.stroke(style: StrokeStyle(lineWidth: 1.075, lineCap: .round, lineJoin: .round))
                        .frame(width: 7.4, height: 7.4)
                        .foregroundStyle(EditorTheme.onAccentFill).opacity(hot ? 1 : 0)
                }
                .frame(width: 21, height: 30).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(appLocalized(title))
        .accessibilityLabel(appLocalized(title))
    }
}
