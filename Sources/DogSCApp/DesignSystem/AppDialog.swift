import AppKit
import SwiftUI

/// App-owned decisions and notices. File pickers and macOS permission prompts
/// retain their system UI; they are not application confirmation dialogs.
struct AppDialog {
    enum Layout {
        case standard, projectDecision, projectDeletion
    }
    struct Action: Identifiable {
        enum Role { case cancel, secondary, primary, destructive }
        let id: String
        let title: String
        var role: Role = .secondary
        var requiresInput = false
        var handler: @MainActor (String) -> Void = { _ in }
    }

    struct Response {
        var actionID: String?
        var input = ""
    }

    let title: String
    let message: String
    var symbol = "info.circle"
    var showsAppIcon = false
    var itemTitle: String? = nil
    var input: String? = nil
    var inputPlaceholder = "预设名称"
    var layout: Layout = .standard
    let actions: [Action]

    static func projectDeletion(_ title: String) -> AppDialog {
        .init(title: "将项目移到废纸篓？", message: "清空废纸篓前，可恢复项目和素材。",
              symbol: "trash", itemTitle: title, layout: .projectDeletion,
              actions: [
                .init(id: "cancel", title: "取消", role: .cancel),
                .init(id: "delete", title: "移到废纸篓", role: .destructive)
              ])
    }

    var cancelActionID: String? {
        actions.first(where: { $0.role == .cancel })?.id
            ?? (actions.count == 1 && actions[0].role != .destructive ? actions[0].id : nil)
    }

    // Emphasis and keyboard defaults are independent. Restart/discard can be
    // the blue action, but only an explicit confirmation may run them.
    var emphasizedActionID: String? {
        actions.first(where: { $0.role == .primary })?.id
            ?? actions.first(where: { $0.role == .destructive })?.id
    }

    // Return never silently selects a destructive action.
    var defaultActionID: String? {
        actions.first(where: { $0.role == .primary })?.id ?? cancelActionID
    }

    func isEnabled(_ action: Action, input: String) -> Bool {
        !action.requiresInput || !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

@MainActor
final class AppDialogInput: ObservableObject {
    @Published var text: String
    init(_ text: String) { self.text = text }
}

/// A compact, left-aligned card shared by project decisions, recorder notices
/// and preset naming. One contour owns its fill, clipping and border.
/// Keep the project identity beside the decision and out of the action row.
struct AppDialogCard: View {
    let dialog: AppDialog
    @ObservedObject var input: AppDialogInput
    static let preferredWidth: CGFloat = 336
    var width: CGFloat = Self.preferredWidth
    let respond: (AppDialog.Response) -> Void
    @FocusState private var inputFocused: Bool
    @State private var dismissHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            information
            actions
        }
        .padding(20)
        .frame(width: width, alignment: .leading)
        .appDialogSurface()
        // Native window shadow extends beyond the hit frame. Presentation is
        // owned by the presenter, after fitting/layout and orderFront finish.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(appLocalized(dialog.title))
        .accessibilityIdentifier("app.dialog.card")
        .onAppear {
            inputFocused = dialog.input != nil
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var information: some View {
        VStack(alignment: .leading, spacing: 0) {
            if dialog.showsAppIcon {
                Image(nsImage: NSApp.applicationIconImage).resizable().scaledToFit()
                    .frame(width: 44, height: 44).padding(.bottom, 12)
                    .accessibilityHidden(true)
            }
            HStack(alignment: .center, spacing: 12) {
                Text(appLocalized(dialog.title))
                    .font(EditorTypography.pageTitle)
                    .accessibilityAddTraits(.isHeader)
                    .foregroundStyle(EditorTheme.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if dialog.layout == .projectDecision, let cancelID = dialog.cancelActionID {
                    Spacer(minLength: 0)
                    dismissButton(cancelID, icon: .close, label: "取消关闭项目")
                }
            }

            if dialog.layout == .projectDeletion, let title = dialog.itemTitle {
                projectSummary(title)
                    .padding(.top, 14)
            } else {
                ViewThatFits(in: .vertical) {
                    message
                    ScrollView { message }.frame(height: 180)
                }
                .frame(maxHeight: 180)
                .padding(.top, 8)

                if let title = dialog.itemTitle {
                    Text(title).font(.appUI(size: 12, weight: .medium))
                        .lineLimit(dialog.layout == .projectDecision ? 1 : 2).truncationMode(.middle)
                        .foregroundStyle(EditorTheme.secondaryText)
                        .padding(.top, 10)
                }
            }

            if dialog.input != nil {
                TextField(appLocalized(dialog.inputPlaceholder), text: $input.text)
                    .textFieldStyle(.plain).font(.appUI(size: 14))
                    .padding(.horizontal, 14).frame(height: 40)
                    .background(EditorTheme.chrome(inputFocused ? 0.09 : 0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .focused($inputFocused)
                    .onSubmit { choose(dialog.defaultActionID) }
                    .accessibilityIdentifier("app.dialog.input")
                    .padding(.top, 16)
                    .animation(SpringMotion.contact, value: inputFocused)
            }
        }
    }

    private func projectSummary(_ title: String) -> some View {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = name.isEmpty ? appLocalized("未命名项目") : name
        return HStack(spacing: 10) {
            AppLineIcon(kind: .projectCards, size: 22)
                .foregroundStyle(EditorTheme.focus)
                .frame(width: 40, height: 40)
                .background(EditorTheme.selectionWash, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: label)
                    .font(.appUI(size: 13, weight: .medium))
                    .foregroundStyle(EditorTheme.primaryText)
                    .lineLimit(1).truncationMode(.middle)
                    .help(label)
                    .accessibilityIdentifier("app.dialog.projectName")
                message
            }
        }
    }

    private var actions: some View {
        // Closing a project already exposes Cancel in the title bar.
        let visible = dialog.actions.filter { dialog.layout != .projectDecision || $0.role != .cancel }
        return ViewThatFits(in: .horizontal) {
            if visible.count <= 2 {
                HStack(spacing: 8) {
                    ForEach(visible) { action in actionButton(action) }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            // Long translations and recovery options need the full width.
            VStack(spacing: 8) {
                ForEach(stackedActions(visible)) { action in actionButton(action, expanded: true) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func dismissButton(_ cancelID: String, icon: AppLineIcon.Kind, label: String) -> some View {
        Button { choose(cancelID) } label: {
            AppLineIcon(kind: icon, size: 16)
                .foregroundStyle(EditorTheme.primaryText)
                .frame(width: 26, height: 26)
                .background(EditorTheme.chrome(dismissHovered ? 0.18 : 0.10), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(RecorderPlainPressButtonStyle())
        .onHover { dismissHovered = $0 }
        .animation(RecorderMotion.fade, value: dismissHovered)
        .accessibilityLabel(appLocalized(label))
        .accessibilityIdentifier("app.dialog.action.\(cancelID)")
        .help(appLocalized(label))
    }

    /// Top to bottom: the answer that moves forward, then the alternatives,
    /// then backing out.
    private func stackedActions(_ actions: [AppDialog.Action]) -> [AppDialog.Action] {
        func rank(_ role: AppDialog.Action.Role) -> Int {
            switch role { case .primary: 0; case .destructive: 1; case .secondary: 2; case .cancel: 3 }
        }
        return actions.enumerated().sorted {
            (rank($0.element.role), $0.offset) < (rank($1.element.role), $1.offset)
        }.map(\.element)
    }

    private var message: some View {
        Text(appLocalized(dialog.message))
            .font(.appUI(size: 12)).foregroundStyle(EditorTheme.secondaryText)
            .lineSpacing(3).frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    private func actionButton(_ action: AppDialog.Action, expanded: Bool = false) -> some View {
        AppDialogButton(title: action.title, primary: dialog.emphasizedActionID == action.id, expanded: expanded) {
            choose(action.id)
        }
        .disabled(!dialog.isEnabled(action, input: input.text))
        .accessibilityIdentifier("app.dialog.action.\(action.id)")
    }

    private func choose(_ id: String?) {
        guard let action = dialog.actions.first(where: { $0.id == id }),
              dialog.isEnabled(action, input: input.text) else { return }
        respond(.init(actionID: action.id, input: input.text))
    }
}

/// Update offers are nonmodal, but share the same surface and controls as
/// app decisions. The owner of each dialog still handles its own shortcuts.
extension View {
    func appDialogSurface() -> some View {
        let shape = RoundedRectangle(cornerRadius: EditorInterfaceRadius.floating, style: .continuous)
        return background(EditorTheme.panelRaised, in: shape)
            .overlay { shape.strokeBorder(EditorTheme.chrome(0.20), lineWidth: 0.5).allowsHitTesting(false) }
            .tint(EditorTheme.focus)
            .appControlFocusAppearance()
    }
}

struct AppDialogButton: View {
    let title: String
    var primary = false
    var expanded = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(appLocalized(title))
                .lineLimit(1)
                .frame(minWidth: 40, maxWidth: expanded ? .infinity : nil)
        }
        .buttonStyle(.appSheet(primary ? .primary : .normal))
    }
}

/// Retains the existing application-modal decision boundary used by close and
/// delete. Actions run only AFTER the card is removed and focus is restored.
@MainActor
enum AppDialogPresenter {
    private static var activeID: UUID?
    private static var dismissActive: (() -> Void)?
    static var isPresenting: Bool { activeID != nil }

    static func cancel(id: UUID) {
        if activeID == id { dismissActive?() }
    }

    /// Leave both the triggering SwiftUI action and the Dispatch main queue
    /// before entering AppKit's modal loop. A main-queue work item cannot be
    /// reentered, so runModal inside one starves SwiftUI's button work until
    /// an AppKit-only action (such as Escape) unwinds it.
    static func present(_ dialog: AppDialog, relativeTo suppliedOwner: NSWindow? = nil,
                        id: UUID = UUID(),
                        completion: @escaping @MainActor (AppDialog.Response) -> Void = { _ in }) {
        guard activeID == nil, NSApp.modalWindow == nil else {
            completion(.init(actionID: nil))
            return
        }
        let owner = suppliedOwner ?? NSApp.keyWindow ?? NSApp.mainWindow
        let hadOwner = owner != nil
        activeID = id
        dismissActive = {
            activeID = nil
            dismissActive = nil
            completion(.init(actionID: nil))
        }
        RunLoop.main.perform(inModes: [.default]) { [weak owner] in
            MainActor.assumeIsolated {
                guard activeID == id else { return }
                guard !hadOwner || owner?.isVisible == true else { cancel(id: id); return }
                let response = runModal(dialog, relativeTo: owner, id: id)
                completion(response)
            }
        }
    }

    static func response(to dialog: AppDialog, relativeTo owner: NSWindow? = nil) async -> AppDialog.Response {
        await withCheckedContinuation { continuation in
            present(dialog, relativeTo: owner) { continuation.resume(returning: $0) }
        }
    }

    private static func runModal(_ dialog: AppDialog, relativeTo owner: NSWindow?,
                                 id: UUID) -> AppDialog.Response {
        let screen = owner?.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1024, height: 768)
        let width = min(AppDialogCard.preferredWidth, visible.width - 32)
        let input = AppDialogInput(dialog.input ?? "")
        let panel = AppDialogPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        var response = AppDialog.Response(actionID: nil)
        var finished = false
        let finish: (AppDialog.Response) -> Void = { value in
            guard !finished else { return }
            finished = true
            response = value
            NSApp.stopModal()
        }
        panel.onCancel = { finish(.init(actionID: dialog.cancelActionID, input: input.text)) }
        panel.onReturn = {
            guard let action = dialog.actions.first(where: { $0.id == dialog.defaultActionID }),
                  dialog.isEnabled(action, input: input.text) else { return }
            finish(.init(actionID: action.id, input: input.text))
        }
        let host = NSHostingController(rootView: AppDialogCard(dialog: dialog, input: input, width: width, respond: finish))
        panel.contentViewController = host
        panel.appearance = nil
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The WindowServer draws beyond the content bounds without requiring
        // a large transparent, click-blocking rectangle around the card.
        panel.hasShadow = true
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        panel.isMovable = false
        panel.hidesOnDeactivate = true
        panel.level = NSWindow.Level(rawValue: max(NSWindow.Level.modalPanel.rawValue, owner?.level.rawValue ?? 0) + 1)
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        panel.identifier = NSUserInterfaceItemIdentifier("dogsc.app-dialog")
        appLocalizeWindowTitle(panel, dialog.title)
        host.view.layoutSubtreeIfNeeded()
        let size = host.view.fittingSize
        // A decision appears over the thing it is about: centred on the
        // window that asked, wherever that window is, kept on screen.
        let anchor = owner.flatMap { $0.isVisible ? $0.frame : nil } ?? visible
        let proposedY = anchor.midY - size.height / 2
        panel.setFrame(NSRect(x: min(max(anchor.midX - size.width / 2, visible.minX + 16), visible.maxX - size.width - 16),
                              y: min(max(proposedY, visible.minY + 16), visible.maxY - size.height - 16),
                              width: size.width, height: size.height), display: false)
        host.view.layoutSubtreeIfNeeded()
        AppWindowSurface.clip(host.view, radius: EditorInterfaceRadius.floating)
        dismissActive = { finish(.init(actionID: nil)) }
        FirstUseTourController.setAppDialogPresented(true)
        let closeObserver = owner.map { window in
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
                MainActor.assumeIsolated { cancel(id: id) }
            }
        }
        // Fitting a hosting view can already run SwiftUI.onAppear offscreen.
        // Begin the actual entrance here so measurement cannot consume it.
        let reducesMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        panel.contentView?.displayIfNeeded()
        panel.invalidateShadow()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reducesMotion ? 0.1 : 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
        NSApp.runModal(for: panel)
        panel.onCancel = nil
        panel.onReturn = nil
        // The answer is already in hand; the card only needs a moment to leave.
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.orderOut(nil)
            panel.contentViewController = nil
            panel.close()
        } else {
            panel.ignoresMouseEvents = true
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().alphaValue = 0
            }, completionHandler: {
                MainActor.assumeIsolated {
                    panel.orderOut(nil)
                    panel.contentViewController = nil
                    panel.close()
                }
            })
        }
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        dismissActive = nil
        activeID = nil
        if owner?.isVisible == true, NSApp.isActive { owner?.makeKeyAndOrderFront(nil) }
        FirstUseTourController.setAppDialogPresented(false)
        return response
    }
}

private final class AppDialogPanel: NSPanel {
    var onCancel: (() -> Void)?
    var onReturn: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
    override func performClose(_ sender: Any?) { onCancel?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onCancel?() }
        else if event.keyCode == 36 || event.keyCode == 76 { onReturn?() }
        else { super.keyDown(with: event) }
    }
}

extension View {
    func appDialog(_ pending: Binding<AppDialog?>) -> some View {
        background {
            if let dialog = pending.wrappedValue {
                AppDialogAnchor(isPresented: Binding(
                    get: { pending.wrappedValue != nil },
                    set: { if !$0 { pending.wrappedValue = nil } }
                ), makeDialog: { dialog }).frame(width: 0, height: 0)
            }
        }
    }

    func appDialog(isPresented: Binding<Bool>, makeDialog: @escaping @MainActor () -> AppDialog) -> some View {
        background(AppDialogAnchor(isPresented: isPresented, makeDialog: makeDialog).frame(width: 0, height: 0))
    }
}

private struct AppDialogAnchor: NSViewRepresentable {
    @Binding var isPresented: Bool
    let makeDialog: @MainActor () -> AppDialog
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.update(view: view, binding: $isPresented, makeDialog: makeDialog)
    }
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.cancel() }

    @MainActor final class Coordinator {
        private var requestID: UUID?
        func cancel() {
            if let requestID { AppDialogPresenter.cancel(id: requestID) }
            requestID = nil
        }
        func update(view: NSView, binding: Binding<Bool>, makeDialog: @escaping @MainActor () -> AppDialog) {
            guard binding.wrappedValue else { cancel(); return }
            guard requestID == nil else { return }
            let id = UUID()
            requestID = id
            // Leave SwiftUI's update pass and the triggering mouse-up before
            // entering AppKit's modal loop or giving an input field focus.
            DispatchQueue.main.async { [weak self, weak view] in
                self?.present(id: id, view: view, binding: binding, makeDialog: makeDialog)
            }
        }
        private func present(id: UUID, view: NSView?, binding: Binding<Bool>, makeDialog: @escaping @MainActor () -> AppDialog) {
            guard requestID == id else { return }
            guard binding.wrappedValue, let view else { cancel(); return }
            // An error can arrive while a confirmation or file picker is open.
            // Keep it pending, rather than nesting modals or losing the notice.
            if view.window == nil || AppDialogPresenter.isPresenting || NSApp.modalWindow != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self, weak view] in
                    self?.present(id: id, view: view, binding: binding, makeDialog: makeDialog)
                }
                return
            }
            guard let owner = view.window else { return }
            let dialog = makeDialog()
            AppDialogPresenter.present(dialog, relativeTo: owner, id: id) { [weak self] response in
                guard let self, self.requestID == id else { return }
                self.requestID = nil
                binding.wrappedValue = false
                dialog.actions.first(where: { $0.id == response.actionID })?.handler(response.input)
            }
        }
    }
}
