import AppKit
import SwiftUI

extension View {
    /// Space remains the workspace transport key. Only the focused menu
    /// trigger handles Return/Down, without adding a window-wide shortcut.
    func editorPopoverKeyboardEntry(action: @escaping () -> Void) -> some View {
        modifier(EditorPopoverKeyboardEntry(action: action))
    }

    /// Instant borderless popover whose body and arrow share one surface fill
    /// without macOS's translucent `NSPopoverFrame` arrow seam or ~200 ms
    /// pop-in/out animation lag.
    func editorPopover<Content: View>(
        isPresented: Binding<Bool>,
        arrowEdge: Edge = .top,
        establishesKeyboardEntry: Bool = true,
        background: Color = EditorTheme.panelRaised,
        companion: EditorPopoverCompanion? = nil,
        animatesEntrance: Bool = false,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        self.background {
            EditorFastPopoverAnchor(
                isPresented: isPresented,
                arrowEdge: arrowEdge,
                establishesKeyboardEntry: establishesKeyboardEntry,
                background: background,
                companion: companion,
                animatesEntrance: animatesEntrance,
                content: content
            )
            .allowsHitTesting(false)
        }
    }

    /// For menus whose row count changes while open. The measured content
    /// drives an owned window, rather than a cached SwiftUI popover proposal.
    func editorContentSizedPopover<Content: View>(
        isPresented: Binding<Bool>,
        width: CGFloat,
        @ViewBuilder content: () -> Content
    ) -> some View {
        background {
            EditorContentSizedPopoverAnchor(isPresented: isPresented, width: width,
                content: EditorPopoverFocusScope(isPresented: isPresented,
                    establishesKeyboardEntry: true, content: content()))
                .allowsHitTesting(false)
        }
    }
}

/// A neighbouring action can consume the draft before dismissing the panel.
/// A mouse-down anywhere else still discards it, just like Escape.
@MainActor
final class EditorPopoverCompanion {
    private weak var anchor: NSView?

    func contains(_ event: NSEvent) -> Bool {
        guard event.type == .leftMouseDown, let anchor, let window = anchor.window,
              event.window === window else { return false }
        return anchor.bounds.contains(anchor.convert(event.locationInWindow, from: nil))
    }

    struct Marker: NSViewRepresentable {
        let companion: EditorPopoverCompanion
        func makeNSView(context: Context) -> EditorPopoverAnchorView { EditorPopoverAnchorView() }
        func updateNSView(_ view: EditorPopoverAnchorView, context: Context) { companion.anchor = view }
    }
}

private struct EditorPopoverKeyboardEntry: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    let action: () -> Void

    func body(content: Content) -> some View {
        content.onKeyPress(keys: [.return, .downArrow], phases: .down) { press in
            guard isEnabled,
                  press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else {
                return .ignored
            }
            action()
            return .handled
        }
    }
}

private struct EditorPopoverFocusScope<Content: View>: View {
    @Binding var isPresented: Bool
    let establishesKeyboardEntry: Bool
    let content: Content
    @FocusState private var entryHasFocus: Bool
    @State private var entryIsEnabled = true

    var body: some View {
        content
            .appControlFocusAppearance()
            .background(alignment: .topLeading) {
                // Establish keyboard entry without making the content itself
                // a control: nested text fields must keep their own responder.
                if establishesKeyboardEntry {
                    Color.clear.frame(width: 1, height: 1)
                        .focusable(entryIsEnabled, interactions: .edit)
                        .focused($entryHasFocus)
                        .defaultFocus($entryHasFocus, true)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .onAppear { entryHasFocus = true }
                        .onChange(of: entryHasFocus) { _, focused in
                            if !focused { entryIsEnabled = false }
                        }
                }
            }
            .focusSection()
            .onExitCommand { isPresented = false }
    }
}

private struct EditorPopoverDismissKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable () -> Void)? = nil
}

extension EnvironmentValues {
    /// Closes the enclosing `editorPopover` immediately when views like color
    /// palettes submit or cancel inside a custom borderless panel.
    var editorPopoverDismiss: (@MainActor @Sendable () -> Void)? {
        get { self[EditorPopoverDismissKey.self] }
        set { self[EditorPopoverDismissKey.self] = newValue }
    }
}

/// Instant borderless `NSPanel` popover presenter. Body and arrow are drawn in
/// one continuous `EditorUnifiedPopoverShape` filled with `background`, avoiding
/// both macOS's translucent `NSPopoverFrame` arrow color seam and SwiftUI's
/// ~200 ms popover animation lag.
private struct EditorFastPopoverAnchor<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    let arrowEdge: Edge
    let establishesKeyboardEntry: Bool
    let background: Color
    let companion: EditorPopoverCompanion?
    let animatesEntrance: Bool
    let content: () -> Content
    @Environment(\.self) private var environment

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> EditorPopoverAnchorView {
        let view = EditorPopoverAnchorView()
        view.onWindowChange = { [weak coordinator = context.coordinator] in
            coordinator?.scheduleUpdate()
        }
        return view
    }

    func updateNSView(_ view: EditorPopoverAnchorView, context: Context) {
        let coordinator = context.coordinator
        coordinator.anchor = view
        coordinator.configuration = self
        if isPresented {
            coordinator.scheduleUpdate()
        } else {
            coordinator.dismiss(notify: false)
        }
    }

    static func dismantleNSView(_ view: EditorPopoverAnchorView, coordinator: Coordinator) {
        view.onWindowChange = nil
        coordinator.configuration = nil
        coordinator.dismiss(notify: false)
    }

    @MainActor
    final class Coordinator {
        weak var anchor: NSView?
        var configuration: EditorFastPopoverAnchor?
        private var panel: EditorPopoverPanel?
        private var host: NSHostingController<AnyView>?
        private var placement = EditorFastPopoverPlacement()
        private var contentSize: CGSize = .zero
        private var resolvedArrowEdge: Edge?
        private var targetFrame: NSRect?
        private var updateScheduled = false
        private var localMonitor: Any?
        private var globalMonitor: Any?
        private var observers: [NSObjectProtocol] = []

        func scheduleUpdate() {
            guard configuration?.isPresented == true || panel != nil else { return }
            guard !updateScheduled else { return }
            updateScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.updateScheduled = false
                self.update()
            }
        }

        private func update() {
            guard let configuration, configuration.isPresented else {
                dismiss(notify: false)
                return
            }
            guard let anchor, let owner = anchor.window,
                  let screen = owner.screen ?? NSScreen.main else { return }

            if panel == nil {
                present(configuration: configuration, anchor: anchor, owner: owner, screen: screen)
            } else if let panel, let host {
                panel.appearance = appearance(for: configuration.environment)
                host.rootView = makeRootView(configuration, panel: panel)
                place(anchor: anchor, owner: owner, screen: screen, panel: panel, configuration: configuration)
            }
        }

        private func present(
            configuration: EditorFastPopoverAnchor,
            anchor: NSView,
            owner: NSWindow,
            screen: NSScreen
        ) {
            placement = EditorFastPopoverPlacement(arrowEdge: configuration.arrowEdge)
            resolvedArrowEdge = nil
            targetFrame = nil

            let panel = EditorPopoverPanel(
                contentRect: NSRect(x: 0, y: 0, width: 220, height: 120),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.isReleasedWhenClosed = false
            panel.level = NSWindow.Level(rawValue: owner.level.rawValue + 1)
            panel.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
            panel.identifier = NSUserInterfaceItemIdentifier("editor.popover")
            panel.appearance = appearance(for: configuration.environment)

            let host = NSHostingController(rootView: AnyView(EmptyView()))
            host.sizingOptions = []
            self.panel = panel
            self.host = host
            panel.contentViewController = host
            host.rootView = makeRootView(configuration, panel: panel)
            host.view.layoutSubtreeIfNeeded()

            // Measure synchronously before ordering front so frame 0 opens at
            // the exact content dimensions with zero initial jump.
            let measured = host.view.fittingSize
            let arrow = EditorUnifiedPopoverShape.arrowHeight
            let initialWidth = configuration.arrowEdge.isHorizontal
                ? max(measured.width - arrow, 1)
                : max(measured.width, 1)
            let initialHeight = configuration.arrowEdge.isHorizontal
                ? max(measured.height, 1)
                : max(measured.height - arrow, 1)
            contentSize = CGSize(width: ceil(initialWidth), height: ceil(initialHeight))

            place(anchor: anchor, owner: owner, screen: screen, panel: panel, configuration: configuration)
            host.view.layoutSubtreeIfNeeded()
            if configuration.animatesEntrance, !SpringMotion.reducesMotion {
                // Animate the already measured surface, never window geometry.
                host.view.wantsLayer = true
                let reveal = CABasicAnimation(keyPath: "transform")
                let y: CGFloat = resolvedArrowEdge == .top ? 5 : -5
                reveal.fromValue = CATransform3DScale(CATransform3DMakeTranslation(0, y, 0), 0.975, 0.975, 1)
                reveal.toValue = CATransform3DIdentity
                reveal.duration = 0.19
                reveal.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0
                fade.toValue = 1
                fade.duration = 0.12
                host.view.layer?.add(reveal, forKey: "reveal")
                host.view.layer?.add(fade, forKey: "fade")
            }
            owner.addChildWindow(panel, ordered: .above)
            panel.makeKeyAndOrderFront(nil)
            panel.invalidateShadow()
            installDismissal(owner: owner, panel: panel)
        }

        private func place(
            anchor: NSView,
            owner: NSWindow,
            screen: NSScreen,
            panel: NSPanel,
            configuration: EditorFastPopoverAnchor
        ) {
            guard contentSize.width > 0, contentSize.height > 0 else { return }
            let visible = screen.visibleFrame.insetBy(dx: 12, dy: 12)
            let rect = owner.convertToScreen(anchor.convert(anchor.bounds, to: nil))
            let arrow = EditorUnifiedPopoverShape.arrowHeight
            let gap: CGFloat = 4

            let edge: Edge
            if let existing = resolvedArrowEdge {
                edge = existing
            } else {
                edge = resolveArrowEdge(
                    preferred: configuration.arrowEdge,
                    anchorRect: rect,
                    visible: visible,
                    contentSize: contentSize,
                    arrow: arrow,
                    gap: gap
                )
                resolvedArrowEdge = edge
            }

            let panelWidth: CGFloat
            let panelHeight: CGFloat
            let x: CGFloat
            let y: CGFloat
            let arrowCenter: CGFloat

            switch edge {
            case .bottom, .top:
                panelWidth = min(contentSize.width, max(visible.width, 1))
                let availableHeight = edge == .bottom
                    ? visible.maxY - rect.maxY - gap
                    : rect.minY - visible.minY - gap
                panelHeight = min(contentSize.height + arrow, max(availableHeight, min(contentSize.height + arrow, visible.height)))
                x = min(max(rect.midX - panelWidth / 2, visible.minX), max(visible.minX, visible.maxX - panelWidth))
                let rawY = edge == .bottom ? rect.maxY + gap : rect.minY - gap - panelHeight
                y = min(max(rawY, visible.minY), max(visible.minY, visible.maxY - panelHeight))
                arrowCenter = rect.midX - x
            case .trailing, .leading:
                let availableWidth = edge == .trailing
                    ? rect.minX - visible.minX - gap
                    : visible.maxX - rect.maxX - gap
                panelWidth = min(contentSize.width + arrow, max(availableWidth, min(contentSize.width + arrow, visible.width)))
                panelHeight = min(contentSize.height, max(visible.height, 1))
                let rawX = edge == .trailing ? rect.minX - gap - panelWidth : rect.maxX + gap
                x = min(max(rawX, visible.minX), max(visible.minX, visible.maxX - panelWidth))
                y = min(max(rect.midY - panelHeight / 2, visible.minY), max(visible.minY, visible.maxY - panelHeight))
                // Screen Y grows upward; SwiftUI Shape Y grows downward.
                arrowCenter = (y + panelHeight) - rect.midY
            }

            if placement.arrowEdge != edge { placement.arrowEdge = edge }
            if abs(placement.arrowCenter - arrowCenter) > 0.25 { placement.arrowCenter = arrowCenter }

            let frame = NSRect(x: x.rounded(), y: y.rounded(), width: panelWidth.rounded(.up), height: panelHeight.rounded(.up))
            guard targetFrame != frame else { return }
            targetFrame = frame
            panel.setFrame(frame, display: true)
            panel.invalidateShadow()
        }

        private func resolveArrowEdge(
            preferred: Edge,
            anchorRect: NSRect,
            visible: NSRect,
            contentSize: CGSize,
            arrow: CGFloat,
            gap: CGFloat
        ) -> Edge {
            let verticalNeeded = contentSize.height + arrow + gap
            let horizontalNeeded = contentSize.width + arrow + gap
            let roomAbove = visible.maxY - anchorRect.maxY
            let roomBelow = anchorRect.minY - visible.minY
            let roomLeft = anchorRect.minX - visible.minX
            let roomRight = visible.maxX - anchorRect.maxX

            switch preferred {
            case .bottom:
                if roomAbove >= verticalNeeded || roomAbove >= roomBelow { return .bottom }
                return .top
            case .top:
                if roomBelow >= verticalNeeded || roomBelow >= roomAbove { return .top }
                return .bottom
            case .trailing:
                if roomLeft >= horizontalNeeded || roomLeft >= roomRight { return .trailing }
                return .leading
            case .leading:
                if roomRight >= horizontalNeeded || roomRight >= roomLeft { return .leading }
                return .trailing
            }
        }

        private func installDismissal(owner: NSWindow, panel: NSPanel) {
            localMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .keyDown]
            ) { [weak self, weak panel] event in
                guard let self, let panel else { return event }
                if event.type == .keyDown {
                    if event.keyCode == 53 {
                        self.dismiss(notify: true)
                        return nil
                    }
                    return event
                }
                if self.isWindow(event.window, insideOrDescendantOf: panel)
                    || self.configuration?.companion?.contains(event) == true {
                    return event
                }
                let clickedTrigger: Bool
                if let anchor = self.anchor, event.window === anchor.window {
                    clickedTrigger = anchor.bounds.contains(anchor.convert(event.locationInWindow, from: nil))
                } else {
                    clickedTrigger = false
                }
                self.dismiss(notify: true)
                // Consume a click on the trigger itself so its toggle action
                // closes once rather than immediately opening again.
                return clickedTrigger ? nil : event
            }
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                Task { @MainActor in self?.dismiss(notify: true) }
            }
            for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.willCloseNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: owner, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.dismiss(notify: true) }
                })
            }
            observers.append(NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.dismiss(notify: true) }
            })
        }

        private func isWindow(_ candidate: NSWindow?, insideOrDescendantOf panel: NSWindow) -> Bool {
            var current = candidate
            while let window = current {
                if window === panel { return true }
                current = window.parent
            }
            return false
        }

        func dismiss(notify: Bool) {
            updateScheduled = false
            if let localMonitor { NSEvent.removeMonitor(localMonitor) }
            if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
            localMonitor = nil
            globalMonitor = nil
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
            let current = panel
            let owner = current?.parent
            let wasKey = current?.isKeyWindow == true
            panel = nil
            host = nil
            contentSize = .zero
            resolvedArrowEdge = nil
            targetFrame = nil
            if let current { current.parent?.removeChildWindow(current) }
            current?.orderOut(nil)
            current?.contentViewController = nil
            current?.close()
            if wasKey, NSApp.isActive { owner?.makeKeyAndOrderFront(nil) }
            if notify, configuration?.isPresented == true {
                configuration?.isPresented = false
            }
        }

        private func makeRootView(_ configuration: EditorFastPopoverAnchor, panel: NSPanel) -> AnyView {
            AnyView(
                EditorUnifiedPopoverViewport(
                    background: configuration.background,
                    placement: placement,
                    onResize: { [weak self, weak panel] size in
                        DispatchQueue.main.async {
                            guard let self, let panel, self.panel === panel,
                                  size.width.isFinite, size.height.isFinite,
                                  size.width > 0, size.height > 0,
                                  abs(self.contentSize.width - size.width) > 0.5
                                    || abs(self.contentSize.height - size.height) > 0.5 else { return }
                            self.contentSize = size
                            if let anchor = self.anchor,
                               let owner = anchor.window,
                               let screen = owner.screen ?? NSScreen.main,
                               let config = self.configuration {
                                self.place(anchor: anchor, owner: owner, screen: screen, panel: panel, configuration: config)
                            }
                        }
                    }
                ) {
                    EditorPopoverFocusScope(
                        isPresented: configuration.$isPresented,
                        establishesKeyboardEntry: configuration.establishesKeyboardEntry,
                        content: configuration.content()
                    )
                }
                .environment(\.self, configuration.environment)
                .environment(\.editorPopoverDismiss) { [weak self] in
                    self?.dismiss(notify: true)
                }
            )
        }

        private func appearance(for environment: EnvironmentValues) -> NSAppearance? {
            NSAppearance(named: environment.colorScheme == .dark ? .darkAqua : .aqua)
        }
    }
}

private final class EditorPopoverPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class EditorFastPopoverPlacement: ObservableObject {
    @Published var arrowEdge: Edge
    @Published var arrowCenter: CGFloat = 120

    init(arrowEdge: Edge = .bottom) {
        self.arrowEdge = arrowEdge
    }

    var arrowPaddingEdge: Edge.Set {
        switch arrowEdge {
        case .top: .top
        case .bottom: .bottom
        case .leading: .leading
        case .trailing: .trailing
        }
    }
}

private struct EditorUnifiedPopoverViewport<Content: View>: View {
    let background: Color
    @ObservedObject var placement: EditorFastPopoverPlacement
    let onResize: (CGSize) -> Void
    let content: () -> Content

    var body: some View {
        let shape = EditorUnifiedPopoverShape(
            arrowEdge: placement.arrowEdge,
            arrowCenter: placement.arrowCenter
        )
        content()
            .fixedSize()
            .onGeometryChange(for: CGSize.self) { proxy in
                CGSize(width: proxy.size.width.rounded(.up), height: proxy.size.height.rounded(.up))
            } action: { onResize($0) }
            .padding(placement.arrowPaddingEdge, EditorUnifiedPopoverShape.arrowHeight)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(background, in: shape)
            .clipShape(shape)
            .overlay {
                shape.stroke(EditorTheme.chrome(0.18), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
    }
}

/// One continuous outline for popover body + curved pointer on any of the four
/// edges, so body and arrow always share a single seamless surface fill and
/// hairline border.
private struct EditorUnifiedPopoverShape: Shape {
    static let arrowHeight: CGFloat = 10
    static let arrowHalfWidth: CGFloat = 10
    static let cornerRadius: CGFloat = 10

    let arrowEdge: Edge
    let arrowCenter: CGFloat

    func path(in rect: CGRect) -> Path {
        let inset = rect.insetBy(dx: 0.5, dy: 0.5)
        guard inset.width > 2, inset.height > 2 else { return Path() }

        switch arrowEdge {
        case .bottom:
            return baseBottomPath(in: inset, arrowX: arrowCenter)
        case .top:
            return baseBottomPath(in: inset, arrowX: arrowCenter)
                .applying(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: rect.height))
        case .trailing:
            let transposed = CGRect(x: inset.minY, y: inset.minX, width: inset.height, height: inset.width)
            return baseBottomPath(in: transposed, arrowX: arrowCenter)
                .applying(CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0))
        case .leading:
            let transposed = CGRect(x: inset.minY, y: inset.minX, width: inset.height, height: inset.width)
            return baseBottomPath(in: transposed, arrowX: arrowCenter)
                .applying(CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: rect.width, ty: 0))
        }
    }

    private func baseBottomPath(in rect: CGRect, arrowX: CGFloat) -> Path {
        let bodyHeight = max(rect.height - Self.arrowHeight, 0)
        let radius = min(Self.cornerRadius, rect.width / 2, bodyHeight / 2)
        let bodyBottom = rect.minY + bodyHeight
        let minCenter = rect.minX + radius + Self.arrowHalfWidth
        let maxCenter = rect.maxX - radius - Self.arrowHalfWidth
        let cx = maxCenter >= minCenter ? min(max(arrowX, minCenter), maxCenter) : rect.midX

        var path = Path()
        path.move(to: CGPoint(x: rect.minX + radius, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + radius), control: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: bodyBottom - radius))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - radius, y: bodyBottom), control: CGPoint(x: rect.maxX, y: bodyBottom))
        path.addLine(to: CGPoint(x: cx + 10, y: bodyBottom))
        path.addQuadCurve(to: CGPoint(x: cx + 6, y: bodyBottom + 2), control: CGPoint(x: cx + 8, y: bodyBottom))
        path.addLine(to: CGPoint(x: cx + 2.5, y: bodyBottom + 7))
        path.addQuadCurve(to: CGPoint(x: cx - 2.5, y: bodyBottom + 7), control: CGPoint(x: cx, y: bodyBottom + 11))
        path.addLine(to: CGPoint(x: cx - 6, y: bodyBottom + 2))
        path.addQuadCurve(to: CGPoint(x: cx - 10, y: bodyBottom), control: CGPoint(x: cx - 8, y: bodyBottom))
        path.addLine(to: CGPoint(x: rect.minX + radius, y: bodyBottom))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: bodyBottom - radius), control: CGPoint(x: rect.minX, y: bodyBottom))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
        path.addQuadCurve(to: CGPoint(x: rect.minX + radius, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        path.closeSubpath()
        return path
    }
}

private extension Edge {
    var isHorizontal: Bool {
        self == .leading || self == .trailing
    }
}

extension NSEvent {
    /// AppKit can deliver a popover's keys through its owner window even when
    /// the first responder belongs to the presented window. Workspace monitors
    /// must leave these events to that responder instead of playing or editing.
    var targetsPresentedContent: Bool {
        guard let eventWindow = window else { return false }
        return MainActor.assumeIsolated {
            guard let responder = eventWindow.firstResponder as? NSView,
                  let responderWindow = responder.window else { return false }
            return responderWindow !== eventWindow
        }
    }
}
