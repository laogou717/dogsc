import AppKit
import Combine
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
        case none, offer, checking, downloading, preparing, waiting, installing, complete, failed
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

        var showsProgress: Bool { stage == .checking || stage == .downloading || stage == .preparing || stage == .waiting || stage == .installing }
        var showInSidebar: Bool { stage != .none }
    }

    // Sparkle owns the live reply. Only the build and the visible version
    // survive dismissal. A later click must acquire a fresh offer.
    struct Reminder: Codable, Equatable {
        let build: String
        let version: String
    }
    private struct StoredReminder: Codable {
        let installedBuild: String
        let offer: Reminder
    }
    private static let reminderKey = "DogSC.update.reminder"
    private let preferences: UserDefaults?
    private let installedBuild: String
    @Published private(set) var reminder: Reminder?

    func remember(_ offer: Reminder?) {
        guard reminder != offer else { return }
        reminder = offer
        guard let preferences else { return }
        if let offer {
            let record = StoredReminder(installedBuild: installedBuild, offer: offer)
            preferences.set(try? PropertyListEncoder().encode(record), forKey: Self.reminderKey)
        } else {
            preferences.removeObject(forKey: Self.reminderKey)
        }
    }

    var sidebarPage: Page {
        guard page.title.isEmpty, let reminder else { return page }
        // Keep the current session ID stable across redraws, but never
        // resurrect a button/action from a completed update session.
        var offer = page
        offer.title = "发现新版本"
        offer.stage = .offer
        offer.version = reminder.version
        return offer
    }

    @Published private(set) var page = Page(title: "")
    @Published var progress: Double?
    // A single Sparkle reply belongs to the current page. Moving between
    // Settings and the rail must not dismiss the offer or start another check.
    private(set) var usesSidebar = false
    private var window: KeyPanel?
    private var activation: AnyCancellable?
    private var retry: Task<Void, Never>?
    var isWaitingToPresent: Bool { activation != nil || retry != nil }
    var isVisible: Bool { window?.isVisible == true }

    enum Presentation { case inactive, busy, ready }
    private let automaticPresentation: @MainActor () -> Presentation

    init(preferences: UserDefaults? = nil, installedBuild: String = "",
         automaticPresentation: @escaping @MainActor () -> Presentation = {
        guard NSApp.isActive else { return .inactive }
        guard NSRunningApplication.current.ownsMenuBar, !WindowCoordinator.updateRequiresWaiting,
              WindowCoordinator.recorderModel?.captureSetup.isPresentingSelection != true,
              RecorderPopoverPresenter.shared.identifier == nil,
              NSApp.modalWindow == nil, NSApp.keyWindow?.attachedSheet == nil,
              NSApp.keyWindow?.sheetParent == nil, NSEvent.pressedMouseButtons == 0 else { return .busy }
        return .ready
    }) {
        self.automaticPresentation = automaticPresentation
        self.preferences = preferences
        self.installedBuild = installedBuild
        if let data = preferences?.data(forKey: Self.reminderKey) {
            if let saved = try? PropertyListDecoder().decode(StoredReminder.self, from: data),
               !installedBuild.isEmpty, saved.installedBuild == installedBuild {
                reminder = saved.offer
            } else {
                preferences?.removeObject(forKey: Self.reminderKey)
            }
        }
    }

    func show(_ page: Page, inFront: Bool = true) {
        stopWaitingForActivation()
        progress = nil
        self.page = page
        guard !usesSidebar else { return }
        if inFront { focus() }
        else { presentWhenIdle() }
    }

    private func presentWhenIdle() {
        stopWaitingForActivation()
        switch automaticPresentation() {
        case .ready:
            focus()
        case .inactive:
            // Sleep until the user comes back. No polling in other apps.
            activation = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification, object: NSApp)
                .sink { [weak self] _ in self?.presentWhenIdle() }
        case .busy:
            retry = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.presentWhenIdle()
            }
        }
    }

    enum Choice { case primary, secondary }

    func choose(_ choice: Choice, on id: UUID) {
        guard page.id == id,
              let action = choice == .primary ? page.primary : page.secondary else { return }
        // Sparkle can reply asynchronously. Consume a choice before invoking it,
        // so a double click or a stale keyboard event cannot answer twice.
        if !action.repeatable {
            stopWaitingForActivation()
            page.secondary = nil
            page.primary = nil
        }
        action.perform()
    }

    func replaceNotes(_ notes: String) {
        page.notes = notes
        if let window { fit(window) }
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
            panel.hidesOnDeactivate = true
            panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
            panel.level = CaptureWindowLevelPolicy.settingsLevel(among: NSApp.windows)
            panel.onCancel = { [weak self] in
                guard let self else { return }
                if page.secondary != nil { choose(.secondary, on: page.id) }
                else if page.canAcknowledgeOnClose { choose(.primary, on: page.id) }
            }
            window = panel
            fit(panel, openingFrom: owner)
        } else if let window {
            fit(window)
        }
        window?.makeKeyAndOrderFront(nil)
    }

    private func fit(_ panel: KeyPanel, openingFrom owner: NSWindow? = nil) {
        let initial = panel.contentViewController == nil
        // Measure the new stage before installing it. A reused host can still
        // report the preceding stage's size until the next layout pass.
        let host = NSHostingController(rootView: UpdateDialogCard(dialog: self))
        host.sizingOptions = []
        let measured = host.sizeThatFits(in: UpdateDialogCard.maximumSize)
        let size = NSSize(width: ceil(measured.width), height: ceil(measured.height))
        let anchor = initial ? (owner?.isVisible == true ? owner?.frame : nil) : panel.frame
        panel.contentViewController = host
        if let bounds = (owner?.screen ?? panel.screen ?? NSScreen.main)?.visibleFrame {
            panel.setFrame(AppSettingsWindowController.frame(size: size, centeredOn: anchor, in: bounds), display: true)
        } else {
            panel.setContentSize(size)
        }
        host.view.layoutSubtreeIfNeeded()
        AppWindowSurface.clip(host.view, radius: EditorInterfaceRadius.floating)
        panel.invalidateShadow()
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
        activation = nil
        retry?.cancel()
        retry = nil
    }

    private final class KeyPanel: NSPanel {
        override var canBecomeKey: Bool { true }
        var onCancel: (() -> Void)?
        override func performClose(_ sender: Any?) { onCancel?() }
        override func cancelOperation(_ sender: Any?) { onCancel?() }
    }
}

struct UpdateDialogCard: View {
    static let maximumSize = CGSize(width: 360, height: 260)
    @ObservedObject var dialog: UpdateDialog

    var body: some View {
        let page = dialog.page
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 11) {
                DogMark(size: 38)
                VStack(alignment: .leading, spacing: 3) {
                    Text(appLocalized(page.title)).font(EditorTypography.pageTitle)
                        .accessibilityAddTraits(.isHeader)
                    if !page.version.isEmpty {
                        Text(verbatim: page.version).font(.appUI(size: 12.5)).foregroundStyle(EditorTheme.secondaryText)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            if !page.notes.isEmpty {
                ViewThatFits(in: .vertical) {
                    notes(page.notes)
                    scrollingNotes(page.notes)
                }
                .font(.appUI(size: 13))
            } else if let url = page.notesLink {
                Link(appLocalized("查看更新说明"), destination: url)
                    .font(.appUI(size: 13)).foregroundStyle(EditorTheme.focus)
            }
            if page.showsProgress {
                HStack(spacing: 10) {
                    if let progress = dialog.progress {
                        // Show the same sample as the label, even when the
                        // download just finished and extraction starts at 0.
                        GeometryReader { area in
                            Capsule().fill(EditorTheme.chrome(0.09))
                                .overlay(alignment: .leading) {
                                    Capsule().fill(EditorTheme.accent).frame(width: area.size.width * progress)
                                }
                        }
                        .frame(height: 5)
                        .accessibilityHidden(true)
                        Text(progress, format: .percent.precision(.fractionLength(0)))
                            .font(.appUI(size: 12, weight: .medium)).monospacedDigit()
                            .foregroundStyle(EditorTheme.focus).frame(width: 38, alignment: .trailing)
                    } else {
                        ProgressView().progressViewStyle(.linear).tint(EditorTheme.accent)
                    }
                }
                .frame(height: 16)
            }
            if page.secondary != nil || page.primary != nil {
                HStack(spacing: 8) {
                    Spacer()
                    if let action = page.secondary {
                        AppDialogButton(title: action.title) { dialog.choose(.secondary, on: page.id) }
                            .keyboardShortcut(.cancelAction)
                    }
                    if let action = page.primary {
                        AppDialogButton(title: action.title, primary: true) { dialog.choose(.primary, on: page.id) }
                            .keyboardShortcut(.defaultAction)
                    }
                }
            }
        }
        .padding(20)
        .frame(width: Self.maximumSize.width, alignment: .leading)
        .foregroundStyle(EditorTheme.primaryText)
        .appDialogSurface()
    }

    private func scrollingNotes(_ value: String) -> some View {
        // Let a partially visible line trail off. At the end the padding
        // scrolls under the fade, leaving the last line fully readable.
        let fade: CGFloat = 16
        return ScrollView { notes(value).padding(.bottom, fade) }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 108)
            .overlay(alignment: .bottom) {
                LinearGradient(colors: [EditorTheme.panelRaised.opacity(0), EditorTheme.panelRaised],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: fade)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }

    private func notes(_ value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(value.split(whereSeparator: \.isNewline).enumerated()), id: \.offset) { _, line in
                let text = line.trimmingCharacters(in: .whitespaces)
                let bullet = ["- ", "* ", "• "].contains { text.hasPrefix($0) }
                if text.hasPrefix("### ") {
                    Text(verbatim: String(text.dropFirst(4))).fontWeight(.semibold)
                } else if !text.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        if bullet { Text("•").foregroundStyle(EditorTheme.tertiaryText).accessibilityHidden(true) }
                        Text(verbatim: bullet ? String(text.dropFirst(2)) : text)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}
