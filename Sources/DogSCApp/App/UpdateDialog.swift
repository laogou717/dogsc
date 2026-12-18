import AppKit
import SwiftUI

/// One nonmodal window follows the update from the first choice through relaunch.
@MainActor
final class UpdateDialog: ObservableObject {
    struct Action {
        let title: String
        let perform: () -> Void
        let repeatable: Bool
        init(_ title: String, repeatable: Bool = false, _ perform: @escaping () -> Void) {
            self.repeatable = repeatable
            self.title = title
            self.perform = perform
        }
    }

    enum Stage {
        case none, offer, downloading, preparing, ready, installing, complete, failed
    }

    struct Page {
        let id = UUID()
        var title: String
        var version = ""
        var notes = ""
        var notesLink: URL?
        var secondary: Action?
        var primary: Action?
        var canAcknowledgeOnClose = false
        var stage: Stage = .none

        var showsProgress: Bool { stage == .downloading || stage == .preparing || stage == .installing }
        var showInSidebar: Bool { stage != .none }
        var readyToInstall: Bool { stage == .ready }
    }

    @Published private(set) var page = Page(title: "")
    @Published var progress: Double?
    // A single Sparkle reply belongs to the current page. Moving between
    // Settings and the rail must not dismiss the offer or start another check.
    private(set) var usesSidebar = false
    private var window: KeyPanel?
    private var activation: NSObjectProtocol?

    func show(_ page: Page, inFront: Bool = true) {
        self.page = page
        progress = nil
        guard !usesSidebar else { return }
        if inFront || NSApp.isActive {
            focus()
        } else if activation == nil {
            // A scheduled check must not take focus from the app being recorded.
            activation = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: NSApp, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.focus() } }
        }
    }

    enum Choice { case primary, secondary }

    func choose(_ choice: Choice, on id: UUID) {
        guard page.id == id,
              let action = choice == .primary ? page.primary : page.secondary else { return }
        // Sparkle can reply asynchronously. Consume a choice before invoking it,
        // so a double click or a stale keyboard event cannot answer twice.
        if !action.repeatable {
            page.secondary = nil
            page.primary = nil
        }
        action.perform()
    }

    func replaceNotes(_ notes: String) {
        page.notes = notes
    }

    func useSidebar() {
        usesSidebar = true
        hidePanel()
    }

    func focus() {
        guard !page.title.isEmpty else { return }
        usesSidebar = false
        stopWaitingForActivation()
        if window == nil {
            let owner = NSApp.keyWindow
            let panel = KeyPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
            panel.title = appLocalized("软件更新")
            panel.identifier = .init("dogsc.update")
            panel.isReleasedWhenClosed = false
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.animationBehavior = .none
            panel.isMovableByWindowBackground = true
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
            let host = NSHostingController(rootView: UpdateDialogCard(dialog: self))
            panel.contentViewController = host
            let size = host.view.fittingSize
            panel.setContentSize(size)
            panel.center()
            if let owner, let bounds = owner.screen?.visibleFrame, owner.isVisible {
                panel.setFrameOrigin(NSPoint(
                    x: min(max(bounds.minX, owner.frame.midX - size.width / 2), bounds.maxX - size.width),
                    y: min(max(bounds.minY, owner.frame.midY - size.height / 2), bounds.maxY - size.height)
                ))
            }
            panel.onCancel = { [weak self] in
                guard let self else { return }
                if page.secondary != nil { choose(.secondary, on: page.id) }
                else if page.canAcknowledgeOnClose { choose(.primary, on: page.id) }
            }
            window = panel
        }
        window?.makeKeyAndOrderFront(nil)
    }

    private func hidePanel() {
        stopWaitingForActivation()
        window?.orderOut(nil)
        window?.contentViewController = nil
        window?.close()
        window = nil
    }

    func dismiss() {
        hidePanel()
        usesSidebar = false
        page = Page(title: "")
        progress = nil
    }

    private func stopWaitingForActivation() {
        if let activation { NotificationCenter.default.removeObserver(activation) }
        activation = nil
    }

    private final class KeyPanel: NSPanel {
        override var canBecomeKey: Bool { true }
        var onCancel: (() -> Void)?
        override func performClose(_ sender: Any?) { onCancel?() }
        override func cancelOperation(_ sender: Any?) { onCancel?() }
    }
}

struct UpdateDialogCard: View {
    @ObservedObject var dialog: UpdateDialog

    var body: some View {
        let page = dialog.page
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                DogMark(size: 52).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(appLocalized(page.title)).font(.appUI(size: 20, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    if !page.version.isEmpty {
                        Text(verbatim: page.version).font(.appUI(size: 14)).foregroundStyle(EditorTheme.secondaryText)
                    }
                }
            }
            .padding(.bottom, 14)

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(page.notes.split(whereSeparator: \.isNewline).enumerated()), id: \.offset) { _, line in
                        let text = line.trimmingCharacters(in: .whitespaces)
                        let bullet = ["- ", "* ", "• "].contains { text.hasPrefix($0) }
                        if !text.isEmpty {
                            HStack(alignment: .firstTextBaseline, spacing: 9) {
                                if bullet { Text("•").foregroundStyle(EditorTheme.tertiaryText).accessibilityHidden(true) }
                                Text(verbatim: bullet ? String(text.dropFirst(2)) : text)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    if page.notes.isEmpty, let url = page.notesLink {
                        Link(appLocalized("查看更新说明"), destination: url)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .font(.appUI(size: 14))
            if page.showsProgress {
                HStack(spacing: 12) {
                    ProgressView(value: dialog.progress).progressViewStyle(.linear)
                        .tint(EditorTheme.accent)
                    if let progress = dialog.progress {
                        Text(progress, format: .percent.precision(.fractionLength(0)))
                            .font(.appUI(size: 13, weight: .medium)).monospacedDigit()
                            .foregroundStyle(EditorTheme.focus).frame(minWidth: 42, alignment: .trailing)
                            .contentTransition(.numericText(value: progress))
                    }
                }.padding(.vertical, 8)
            }
            Rectangle().fill(EditorTheme.hairline).frame(height: 1).padding(.vertical, 12)
            HStack(spacing: 8) {
                Spacer()
                if let action = page.secondary {
                    Button(appLocalized(action.title)) { dialog.choose(.secondary, on: page.id) }
                        .buttonStyle(.appSheet).keyboardShortcut(.cancelAction)
                }
                if let action = page.primary {
                    Button(appLocalized(action.title)) { dialog.choose(.primary, on: page.id) }
                        .buttonStyle(.appSheetPrimary).keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 460, height: 260, alignment: .topLeading)
        .foregroundStyle(EditorTheme.primaryText)
        .background(EditorTheme.panelRaised)
        .clipShape(RoundedRectangle(cornerRadius: EditorInterfaceRadius.floating, style: .continuous))
        .appControlFocusAppearance()
    }
}
