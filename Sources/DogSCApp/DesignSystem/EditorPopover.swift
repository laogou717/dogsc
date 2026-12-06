import AppKit
import SwiftUI

extension View {
    /// Space remains the workspace transport key. Only the focused menu
    /// trigger handles Return/Down, without adding a window-wide shortcut.
    func editorPopoverKeyboardEntry(action: @escaping () -> Void) -> some View {
        modifier(EditorPopoverKeyboardEntry(action: action))
    }

    /// Keep native placement and dismissal without AppKit's ~200 ms popover
    /// pop-in/out animation lag. Content roots leave the background to the
    /// popover so its body and arrow form one surface.
    func editorPopover<Content: View>(
        isPresented: Binding<Bool>,
        arrowEdge: Edge = .top,
        establishesKeyboardEntry: Bool = true,
        background: Color = EditorTheme.panelSurface,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        self.background {
            EditorFastPopoverAnchor(
                isPresented: isPresented,
                arrowEdge: arrowEdge,
                establishesKeyboardEntry: establishesKeyboardEntry,
                background: background,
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

/// Instant AppKit `NSPopover` presenter with `animates = false`, eliminating
/// SwiftUI's ~200 ms popover presentation/dismissal animation lag while keeping
/// native positioning, edge flipping, transient dismissal and keyboard focus.
private struct EditorFastPopoverAnchor<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    let arrowEdge: Edge
    let establishesKeyboardEntry: Bool
    let background: Color
    let content: () -> Content
    @Environment(\.self) private var environment

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> EditorPopoverAnchorView {
        let view = EditorPopoverAnchorView()
        view.onWindowChange = { [weak coordinator = context.coordinator] in
            coordinator?.presentPendingIfNeeded()
        }
        return view
    }

    func updateNSView(_ view: EditorPopoverAnchorView, context: Context) {
        let coordinator = context.coordinator
        coordinator.anchor = view
        coordinator.configuration = self
        if isPresented {
            coordinator.presentOrUpdate()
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
    final class Coordinator: NSObject, NSPopoverDelegate {
        weak var anchor: NSView?
        var configuration: EditorFastPopoverAnchor?
        private var popover: NSPopover?
        private var hostingController: NSHostingController<AnyView>?
        private var pendingPresent = false
        private var lastAnchorDismissTime: TimeInterval = 0

        func presentPendingIfNeeded() {
            guard pendingPresent, configuration?.isPresented == true else { return }
            presentOrUpdate()
        }

        func presentOrUpdate() {
            guard let configuration, configuration.isPresented else { return }
            if let popover, popover.isShown, let host = hostingController {
                popover.appearance = appearance(for: configuration.environment)
                host.rootView = makeRootView(configuration)
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastAnchorDismissTime < 0.25 {
                lastAnchorDismissTime = 0
                DispatchQueue.main.async { [weak self] in
                    self?.configuration?.isPresented = false
                }
                return
            }
            guard let anchor, anchor.window != nil else {
                pendingPresent = true
                return
            }
            pendingPresent = false
            let popover = NSPopover()
            popover.animates = false
            popover.behavior = .transient
            popover.delegate = self
            popover.appearance = appearance(for: configuration.environment)
            let host = NSHostingController(rootView: makeRootView(configuration))
            host.sizingOptions = [.preferredContentSize]
            popover.contentViewController = host
            self.popover = popover
            self.hostingController = host
            popover.show(
                relativeTo: anchor.bounds,
                of: anchor,
                preferredEdge: preferredEdge(for: configuration.arrowEdge)
            )
        }

        func dismiss(notify: Bool) {
            pendingPresent = false
            guard let popover else { return }
            self.popover = nil
            self.hostingController = nil
            popover.delegate = nil
            popover.animates = false
            if popover.isShown {
                popover.close()
            }
            if notify, configuration?.isPresented == true {
                DispatchQueue.main.async { [weak self] in
                    self?.configuration?.isPresented = false
                }
            }
        }

        func popoverWillClose(_ notification: Notification) {
            guard let anchor,
                  let event = NSApp.currentEvent,
                  event.type == .leftMouseDown,
                  event.window === anchor.window else { return }
            let local = anchor.convert(event.locationInWindow, from: nil)
            if anchor.bounds.contains(local) {
                lastAnchorDismissTime = ProcessInfo.processInfo.systemUptime
            }
        }

        func popoverDidClose(_ notification: Notification) {
            guard let closed = notification.object as? NSPopover, closed === popover else { return }
            popover = nil
            hostingController = nil
            if configuration?.isPresented == true {
                DispatchQueue.main.async { [weak self] in
                    self?.configuration?.isPresented = false
                }
            }
        }

        private func makeRootView(_ configuration: EditorFastPopoverAnchor) -> AnyView {
            AnyView(
                EditorPopoverFocusScope(
                    isPresented: configuration.$isPresented,
                    establishesKeyboardEntry: configuration.establishesKeyboardEntry,
                    content: configuration.content()
                )
                .background(configuration.background.ignoresSafeArea())
                .environment(\.self, configuration.environment)
            )
        }

        private func appearance(for environment: EnvironmentValues) -> NSAppearance? {
            NSAppearance(named: environment.colorScheme == .dark ? .darkAqua : .aqua)
        }

        private func preferredEdge(for edge: Edge) -> NSRectEdge {
            switch edge {
            case .top: .minY
            case .bottom: .maxY
            case .leading: .maxX
            case .trailing: .minX
            }
        }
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
