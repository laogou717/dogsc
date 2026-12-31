import AppKit
import SwiftUI

/// Custom floating surface, shared by inputs, destination and recording actions.
/// One panel owns outside-click / Escape dismissal; switching anchors replaces it.
@MainActor
final class RecorderPopoverPresenter: ObservableObject {
    static let shared = RecorderPopoverPresenter()
    private var panel: RecorderConfigurationPanel?
    private let opacity = WindowDissolve()
    @Published private(set) var identifier: String?
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var observers: [NSObjectProtocol] = []

    func toggle(id: String, anchor: NSView, content: AnyView, width: CGFloat) {
        if identifier == id { dismiss(); return }
        dismiss()
        guard let owner = anchor.window, let screen = owner.screen else { return }
        let anchorRect = owner.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let visible = screen.visibleFrame.insetBy(dx: 12, dy: 12)
        let gap: CGFloat = 10
        let roomBelow = owner.frame.minY - visible.minY - gap
        let roomAbove = visible.maxY - owner.frame.maxY - gap
        let maxHeight = max(80, max(roomAbove, roomBelow))
        let x = min(max(anchorRect.midX - width / 2, visible.minX), visible.maxX - width)
        func placedFrame(height: CGFloat) -> NSRect {
            let y = height <= roomBelow ? owner.frame.minY - gap - height
                : min(owner.frame.maxY + gap, visible.maxY - height)
            return NSRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
        }
        let host = NSHostingController(rootView: RecorderPopoverViewport(content: content,
            width: width, maxHeight: maxHeight) { [weak self] height in
            guard let self, self.identifier == id, let panel = self.panel,
                  abs(panel.frame.height - height) > 1 else { return }
            panel.setFrame(placedFrame(height: height), display: true)
            panel.invalidateShadow()
        }.appControlFocusAppearance())
        let height = min(max(host.view.fittingSize.height, 80), maxHeight)
        let frame = placedFrame(height: height)
        // The settings surface must be eligible for the same Space as the bar.
        let mask: NSWindow.StyleMask = owner.styleMask.contains(.nonactivatingPanel)
            ? [.borderless, .nonactivatingPanel] : [.borderless]
        let panel = RecorderConfigurationPanel(contentRect: frame, styleMask: mask, backing: .buffered, defer: false)
        panel.setFrame(frame, display: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none
        panel.hidesOnDeactivate = false
        panel.appearance = nil
        panel.level = NSWindow.Level(rawValue: owner.level.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        panel.contentViewController = host
        panel.identifier = NSUserInterfaceItemIdentifier("recorder.popover.\(id)")
        self.panel = panel
        identifier = id
        owner.addChildWindow(panel, ordered: .above)
        opacity.run(panel, .enter)
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self, weak panel] event in
            if event.type == .keyDown, event.keyCode == 53 { self?.dismiss(); return nil }
            if event.type != .keyDown, event.window !== panel {
                // Clicking the same trigger should close, not close then reopen.
                if anchorRect.contains(NSEvent.mouseLocation) { self?.dismiss(); return nil }
                self?.dismiss()
            }
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.dismiss() }
        }
        for name in [NSWindow.didMoveNotification, NSWindow.willCloseNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: owner, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.dismiss() }
            })
        }
    }

    func dismiss() {
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        localMonitor = nil; globalMonitor = nil
        observers.forEach(NotificationCenter.default.removeObserver); observers = []
        opacity.cancel()
        let current = panel
        panel = nil; identifier = nil
        if let current { current.parent?.removeChildWindow(current) }
        current?.orderOut(nil)
        current?.contentViewController = nil
        current?.close()
    }

    /// File panels own their scheduling and activation. Retain the stable owner
    /// before removing this transient window, without queuing a second handoff.
    func dismissForFilePanel() -> NSWindow? {
        let owner = panel?.parent
        dismiss()
        return owner
    }

    /// Finish the triggering mouse-up before changing the app's workspace phase.
    func dismissAndPerform(_ action: @escaping @MainActor () -> Void) {
        let owner = panel?.parent
        dismiss()
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            if owner?.isVisible == true { owner?.makeKeyAndOrderFront(nil) }
            action()
        }
    }
}

private struct RecorderPopoverViewport: View {
    let content: AnyView
    let width: CGFloat
    let maxHeight: CGFloat
    let onResize: (CGFloat) -> Void
    @State private var contentHeight: CGFloat = 300
    var body: some View {
        let height = min(contentHeight, maxHeight)
        ScrollView(.vertical) {
            content.fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: { value in
                    guard value > 0 else { return }
                    contentHeight = value
                    onResize(min(value, maxHeight))
                }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: width, height: height)
        .recorderSurface(radius: 16)
    }
}

private final class RecorderConfigurationPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func fieldEditor(_ createFlag: Bool, for object: Any?) -> NSText? {
        let editor = super.fieldEditor(createFlag, for: object)
        if let textView = editor as? NSTextView {
            textView.insertionPointColor = SkyInk.action
            textView.selectedTextAttributes = [
                .backgroundColor: SkyInk.action.withAlphaComponent(0.24),
                .foregroundColor: SkyInk.title,
            ]
        }
        return editor
    }
}

struct RecorderPopoverButton<Label: View, Panel: View>: View {
    let id: String
    let title: String
    let width: CGFloat
    let height: CGFloat
    var panelWidth: CGFloat = 290
    @ViewBuilder let label: () -> Label
    @ViewBuilder let panel: () -> Panel
    @State private var pressed = false
    @ObservedObject private var presenter = RecorderPopoverPresenter.shared
    private var cornerRadius: CGFloat { RecorderStyle.controlRadius }
    var body: some View {
        ZStack {
            label()
                .frame(width: width, height: height)
                .background {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(presenter.identifier == id ? EditorTheme.chrome(0.08) : .clear)
                        .frame(width: min(width, 36), height: min(height, 36))
                        .animation(RecorderMotion.quick, value: presenter.identifier)
                }
                .modifier(RecorderPressFeedback(isPressed: pressed))
                .accessibilityHidden(true)
            RecorderPopoverTrigger(id: id, title: title, content: { AnyView(panel()) }, panelWidth: panelWidth,
                                   cornerRadius: cornerRadius,
                                   onPressChange: { pressed = $0 })
        }
        .frame(width: width, height: height)
        .help(appLocalized(title))
    }
}

private struct RecorderPopoverTrigger: NSViewRepresentable {
    @Environment(\.locale) private var locale
    let id: String
    let title: String
    let content: () -> AnyView
    let panelWidth: CGFloat
    let cornerRadius: CGFloat
    let onPressChange: (Bool) -> Void
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> RecorderMenuButtonNSView {
        let button = RecorderMenuButtonNSView()
        button.isBordered = false
        button.title = ""
        button.focusRingType = .none
        button.sendAction(on: .leftMouseUp)
        button.target = context.coordinator
        button.action = #selector(Coordinator.show(_:))
        return button
    }
    func updateNSView(_ view: RecorderMenuButtonNSView, context: Context) {
        _ = locale
        view.onPressChange = onPressChange
        view.hoverCornerRadius = cornerRadius
        context.coordinator.id = id
        context.coordinator.content = content
        context.coordinator.width = panelWidth
        view.setAccessibilityLabel(appLocalized(title))
        view.setAccessibilityIdentifier("recorder.config.\(id)")
    }
    @MainActor final class Coordinator: NSObject {
        var id = ""
        var content: () -> AnyView = { AnyView(EmptyView()) }
        var width: CGFloat = 290
        @objc func show(_ sender: NSView) {
            RecorderPopoverPresenter.shared.toggle(id: id, anchor: sender, content: content(), width: width)
        }
    }
}

struct RecorderPopoverSurface<Content: View>: View {
    var width: CGFloat = 290
    @ViewBuilder let content: () -> Content
    var body: some View {
        content().padding(.horizontal, 12).padding(.vertical, 14).frame(width: width)
            .foregroundStyle(EditorTheme.primaryText)
            .tint(EditorTheme.accent)
            .font(.appUI(size: 13, weight: .medium))
    }
}

struct RecorderTrayCloseButton: View {
    var body: some View {
        Button(action: RecorderPopoverPresenter.shared.dismiss) {
            AppLineIcon(kind: .close, size: 12).foregroundStyle(EditorTheme.secondaryText)
                .frame(width: 24, height: 24).background(EditorTheme.chrome(0.08), in: Circle())
        }
        .buttonStyle(RecorderPlainPressButtonStyle())
        .help(appLocalized("关闭")).accessibilityLabel(appLocalized("关闭"))
    }
}

/// One line in a list. As an alternative it carries a radio mark; as a menu
/// action it is plain text, ticked when it is a setting that is on.
struct RecorderChoiceRow: View {
    let title: String
    var selected = false
    var enabled = true
    var subtitle: String? = nil
    var isAlternative = false
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                if isAlternative {
                    ZStack {
                        Circle().strokeBorder(selected ? EditorTheme.primaryText : EditorTheme.tertiaryText, lineWidth: 1.5)
                        Circle().fill(EditorTheme.primaryText).padding(4)
                            .scaleEffect(selected ? 1 : 0.01).opacity(selected ? 1 : 0)
                    }
                    .frame(width: 15, height: 15)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(appLocalized(title)).font(.appUI(size: 13, weight: selected ? .medium : .regular))
                        .lineLimit(2).multilineTextAlignment(.leading)
                        .foregroundStyle(selected || !isAlternative ? EditorTheme.primaryText : EditorTheme.secondaryText)
                    if let subtitle { Text(subtitle).font(.appUI(size: 11)).foregroundStyle(EditorTheme.tertiaryText).lineLimit(2) }
                }
                Spacer(minLength: 4)
                if !isAlternative {
                    EditorSymbol("checkmark", size: 11).font(.system(size: 11, weight: .bold))
                        .foregroundStyle(EditorTheme.primaryText)
                        .opacity(selected ? 1 : 0).scaleEffect(selected ? 1 : 0.4)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7).frame(maxWidth: .infinity, minHeight: 36)
            .background(hovered ? EditorTheme.chrome(0.08) : .clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(RecorderPlainPressButtonStyle())
        .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: 10))
        .disabled(!enabled).opacity(enabled ? 1 : 0.4)
        .onHover { value in withAnimation(RecorderMotion.fade) { hovered = value } }
        .animation(RecorderMotion.quick, value: selected)
        .accessibilityValue(selected ? appLocalized("已选择") : "")
    }
}

struct RecorderActionList: View {
    let title: String
    let items: [RecorderMenuItem]
    var body: some View {
        RecorderPopoverSurface {
            VStack(alignment: .leading, spacing: 2) {
                Text(appLocalized(title)).font(.appUI(size: 12, weight: .medium)).foregroundStyle(EditorTheme.secondaryText)
                    .padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 6)
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    switch item.kind {
                    case .separator: Rectangle().fill(EditorTheme.hairline).frame(height: 1).padding(.horizontal, 8).padding(.vertical, 5)
                    case .info: Text(appLocalized(item.title)).font(.appUI(size: 12)).foregroundStyle(EditorTheme.secondaryText).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 8).padding(.vertical, 4)
                    case .action:
                        RecorderChoiceRow(title: item.title, selected: item.isOn, enabled: item.isEnabled) {
                            RecorderPopoverPresenter.shared.dismissAndPerform { item.handler?() }
                        }
                    }
                }
            }
        }
    }
}
