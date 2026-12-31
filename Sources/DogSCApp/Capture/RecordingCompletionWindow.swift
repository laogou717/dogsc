import AppKit
import AVFoundation
import QuartzCore
import RecorderCore
import SwiftUI

/// Closing or preparing another take keeps this one. Only the trash action
/// schedules deletion, after a short undo window.
enum RecordingCompletionLayout {
    static let width: CGFloat = 358
    static let stripWidth: CGFloat = 288
    static let inset: CGFloat = 10
    static let radius: CGFloat = 18
    static let saveLinger: TimeInterval = 3
    static let undoWindow: TimeInterval = 5
}

/// What the card shows: the take, or the strip after the user chose.
enum RecordingCompletionState: Equatable {
    case take
    case saved(name: String, folder: String, url: URL)
    case trashed(name: String)
}

@MainActor
final class RecordingCompletionCardModel: ObservableObject {
    @Published var state: RecordingCompletionState = .take
    @Published var thumbnail: CGImage?
    let playback = EditorAssetPreviewPlayback()
}

/// A finished take stays outside the editor until the user chooses its next step.
@MainActor
final class RecordingCompletionWindowController {
    static let windowIdentifier = NSUserInterfaceItemIdentifier("dogsc.recording-completion")
    private var panel: RecordingCompletionPanel?
    private var desktop: RecorderDesktopAccess?
    private var host: NSHostingView<RecordingCompletionCard>?
    private var sessionID: UUID?
    private weak var model: AppModel?
    private let card = RecordingCompletionCardModel()
    private var undoTask: Task<Void, Never>?
    private var lingerTask: Task<Void, Never>?
    /// A delete waiting out its undo window; the files move only after it.
    private var pendingTrash = false

    func show(model: AppModel, preferredScreen: NSScreen?) {
        guard sessionID != model.editorSessionID || panel == nil else { return }
        dismissNow()
        self.model = model
        card.state = .take
        card.thumbnail = nil
        let visible = (preferredScreen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1024, height: 768)
        let maximum = min(visible.width - 40, max(290, (visible.height - 254) * 16 / 9))
        let width = min(RecordingCompletionLayout.width, maximum).rounded(.down)
        let window = RecordingCompletionPanel(contentRect: .zero,
            styleMask: RecorderPanelPolicy.styleMask, backing: .buffered, defer: false)
        appLocalizeWindowTitle(window, "录制完成")
        window.identifier = Self.windowIdentifier
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.animationBehavior = .none
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = true
        window.hidesOnDeactivate = false
        window.isFloatingPanel = true
        window.becomesKeyOnlyIfNeeded = false
        window.level = .floating
        window.collectionBehavior = RecorderPanelPolicy.collectionBehavior
        window.onInteraction = { [weak self] in self?.bringToFront() }
        window.onEscape = { [weak self] in self?.escape() }
        window.onReturn = { [weak self] in self?.edit() }
        window.onUndo = { [weak self] in self?.undoTrash() }
        let view = RecordingCompletionCard(
            model: model, card: card, width: width,
            save: { [weak self] in self?.save() },
            anotherTake: { [weak self] in self?.save(anotherTake: true) },
            edit: { [weak self] in self?.edit() },
            trash: { [weak self] in self?.trash() },
            undo: { [weak self] in self?.undoTrash() },
            open: { [weak self] in self?.openSaved() },
            layoutChanged: { [weak self] in self?.fit(animated: true) })
        let host = RecordingCompletionHostingView(rootView: view)
        host.sizingOptions = [.intrinsicContentSize]
        window.contentView = host
        self.host = host
        panel = window
        sessionID = model.editorSessionID
        fit(animated: false, anchor: visible)
        desktop = RecorderDesktopAccess(frame: window.frame)
        FirstUseTourController.controller(for: .recorder).suspend()
        FirstUseTourController.controller(for: .editor).suspend()
        slideIn(window)
    }

    func bringToFront() {
        guard let panel, !panel.ignoresMouseEvents else { return }
        // Key focus lets Review handle Esc, Return and Undo without moving
        // a full-screen browser back to the desktop on the first click.
        if !NSRunningApplication.current.ownsMenuBar, desktop?.allowsActivation(at: panel.frame) == true {
            NSApp.activate(ignoringOtherApps: true)
        }
        panel.orderFrontRegardless()
        if !panel.isKeyWindow { panel.makeKey() }
    }

    /// The app leaves the completion phase (saved, opened, deleted). A saved
    /// or deleted take keeps its strip up briefly; anything else closes now.
    func close(openingEditor: Bool = false) {
        // Hand the take to the editor without delaying construction of its
        // playback graph. A second readiness notification must not restart it.
        if openingEditor, card.state == .take, let panel {
            guard !panel.ignoresMouseEvents else { return }
            panel.ignoresMouseEvents = true
            panel.onReturn = nil
            panel.onEscape = nil
            dismissAnimated(openingEditor: true)
            return
        }
        switch card.state {
        case .saved, .trashed: return
        case .take: dismissNow()
        }
    }

    // MARK: Actions

    private func save(anotherTake: Bool = false) {
        guard let model, card.state == .take, !model.isResolvingCompletedRecording else { return }
        card.playback.unload()
        let session = model.editorSessionID
        let source = model.project.capture.source
        Task { @MainActor [weak self] in
            guard let self, self.sessionID == session, self.card.state == .take,
                  model.editorSessionID == session, await model.saveCompletedRecording(),
                  model.phase == .setup, let url = model.lastSavedRecordingURL else { return }
            if anotherTake {
                // Saving resets the previous target. Go through the ordinary
                // picker (or studio preview), even for a single display.
                model.confirmRecorderChoice(source)
                return
            }
            self.showStrip(.saved(name: url.deletingPathExtension().lastPathComponent,
                                  folder: url.deletingLastPathComponent().lastPathComponent, url: url),
                           for: RecordingCompletionLayout.saveLinger)
        }
    }

    private func edit() {
        guard let model, card.state == .take, !model.isResolvingCompletedRecording else { return }
        let position = card.playback.time
        let duration = card.playback.duration
        card.playback.unload()
        model.editCompletedRecording(at: position, duration: duration)
    }

    private func escape() {
        switch card.state {
        case .take: save()
        case .trashed: undoTrash()
        case .saved: dismissAnimated()
        }
    }

    /// Takes the card down to the undo strip at once; the package moves to
    /// the Trash only when the undo window ends.
    private func trash() {
        guard let model, card.state == .take, !model.isResolvingCompletedRecording else { return }
        card.playback.unload()
        pendingTrash = true
        showStrip(.trashed(name: model.completedRecordingTitle), for: nil)
        undoTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(RecordingCompletionLayout.undoWindow))
            guard let self, !Task.isCancelled, self.pendingTrash else { return }
            self.pendingTrash = false
            if await model.discardCompletedRecording(resumingLiveInputs: true) {
                self.dismissAnimated()
            } else {
                // Could not move it: the take comes back with the reason.
                self.card.state = .take
                self.fit(animated: true)
            }
        }
    }

    private func undoTrash() {
        guard pendingTrash, case .trashed = card.state else { return }
        pendingTrash = false
        undoTask?.cancel()
        undoTask = nil
        card.state = .take
        fit(animated: true)
    }

    private func openSaved() {
        guard case let .saved(_, _, url) = card.state, let model else { return }
        lingerTask?.cancel()
        dismissAnimated()
        WindowCoordinator.prepareExternalProjectPresentation()
        model.requestOpenProject(at: url)
    }

    private func showStrip(_ state: RecordingCompletionState, for linger: TimeInterval?) {
        card.state = state
        fit(animated: true)
        lingerTask?.cancel()
        guard let linger else { return }
        lingerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(linger))
            guard let self, !Task.isCancelled else { return }
            self.dismissAnimated()
        }
    }

    // MARK: Window

    private func fit(animated: Bool, anchor visibleFrame: NSRect? = nil) {
        guard let panel, let host else { return }
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let visible = visibleFrame ?? panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? panel.frame
        // The card keeps its bottom-right corner where it is.
        let corner = visibleFrame != nil
            ? NSPoint(x: visible.maxX - 28, y: visible.minY + 28)
            : NSPoint(x: panel.frame.maxX, y: panel.frame.minY)
        let proposed = NSRect(x: corner.x - size.width, y: corner.y, width: size.width, height: size.height)
        let frame = RecorderPanelPolicy.frame(centeredOn: proposed, contentSize: size, visibleFrame: visible)
        let reduces = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animated, !reduces, panel.isVisible {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.72, 0.18, 1)
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: true)
        }
        panel.invalidateShadow()
    }

    /// Slides in from the screen edge it sits against.
    private func slideIn(_ window: RecordingCompletionPanel) {
        let target = window.frame
        let reduces = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard !reduces else {
            window.alphaValue = 0
            window.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.14; window.animator().alphaValue = 1 }
            return
        }
        window.alphaValue = 0
        window.setFrame(target.offsetBy(dx: 12, dy: 0), display: false)
        window.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.72, 0.18, 1)
            window.animator().setFrame(target, display: true)
            window.animator().alphaValue = 1
        }
    }

    private func dismissAnimated(openingEditor: Bool = false) {
        guard let panel else { return }
        undoTask?.cancel()
        lingerTask?.cancel()
        let reduces = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = reduces ? 0.08 : 0.15
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            if !reduces && !openingEditor {
                let target = panel.frame.offsetBy(dx: 10, dy: 0)
                panel.animator().setFrame(target, display: true)
            }
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self, weak panel] in
            MainActor.assumeIsolated {
                guard let self, let panel, self.panel === panel else { return }
                self.dismissNow()
            }
        })
    }

    private func dismissNow() {
        undoTask?.cancel()
        lingerTask?.cancel()
        undoTask = nil
        lingerTask = nil
        pendingTrash = false
        card.playback.unload()
        card.state = .take
        desktop?.close()
        desktop = nil
        panel?.onInteraction = nil
        panel?.onEscape = nil
        panel?.onReturn = nil
        panel?.onUndo = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel?.close()
        panel = nil
        host = nil
        sessionID = nil
        model = nil
    }
}

/// The result is shown without activating the app. Its first click should
/// perform the chosen action, rather than being consumed as activation.
private final class RecordingCompletionHostingView: NSHostingView<RecordingCompletionCard> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var needsPanelToBecomeKey: Bool { true }
}

private final class RecordingCompletionPanel: NSPanel {
    var onInteraction: (() -> Void)?
    var onEscape: (() -> Void)?
    var onReturn: (() -> Void)?
    var onUndo: (() -> Void)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            onInteraction?()
            if let field = nameEditor?.delegate as? NSTextField,
               !field.bounds.contains(field.convert(event.locationInWindow, from: nil)) {
                makeFirstResponder(nil)
            }
        }
        super.sendEvent(event)
    }

    private var nameEditor: NSTextView? {
        guard let view = firstResponder as? NSTextView, view.isFieldEditor else { return nil }
        return view
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) {
        if let field = nameEditor?.delegate as? NSTextField { field.cancelOperation(sender) }
        else { onEscape?() }
    }
    override func performClose(_ sender: Any?) { onEscape?() }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if mods == .command, event.charactersIgnoringModifiers == "w" { onEscape?(); return true }
        if let editor = nameEditor {
            // The recorder has no Edit menu. Route text commands locally,
            // and leave Return, Space, Escape and IME composition to AppKit.
            let key = event.charactersIgnoringModifiers?.lowercased()
            if mods == [.command, .shift], key == "z" { editor.undoManager?.redo(); return true }
            guard mods == .command else { return false }
            switch key {
            case "a": editor.selectAll(nil)
            case "c": editor.copy(nil)
            case "x": editor.cut(nil)
            case "v": editor.pasteAsPlainText(nil)
            case "z": editor.undoManager?.undo()
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        if mods == .command, event.charactersIgnoringModifiers == "z" { onUndo?(); return true }
        if mods.isEmpty, event.keyCode == 36 || event.keyCode == 76 {
            if !event.isARepeat { onReturn?() }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
    override func keyDown(with event: NSEvent) {
        guard nameEditor == nil else { return super.keyDown(with: event) }
        if event.keyCode == 53 {
            if !event.isARepeat { onEscape?() }
        } else if event.keyCode == 36 || event.keyCode == 76,
                  event.modifierFlags.intersection([.command, .control, .shift, .option]).isEmpty {
            if !event.isARepeat { onReturn?() }
        } else {
            super.keyDown(with: event)
        }
    }
}

private struct RecordingCompletionCard: View {
    @ObservedObject var model: AppModel
    @ObservedObject var card: RecordingCompletionCardModel
    let width: CGFloat
    let save: () -> Void
    let anotherTake: () -> Void
    let edit: () -> Void
    let trash: () -> Void
    let undo: () -> Void
    let open: () -> Void
    let layoutChanged: () -> Void
    @State private var duration: TimeInterval?
    @State private var dimensions: CGSize?
    @State private var loadingPreview = true
    @State private var titleBeforeEditing: String?

    var body: some View {
        Group {
            switch card.state {
            case .take: take
            case let .saved(name, folder, _):
                strip(title: appLocalized("已保存"), detail: String(format: appLocalized("%@ · %@"), name, folder),
                      dimmed: false, action: appLocalized("打开"), perform: open,
                      seconds: RecordingCompletionLayout.saveLinger)
            case let .trashed(name):
                strip(title: appLocalized("已移到废纸篓"), detail: name, dimmed: true,
                      action: appLocalized("撤销"), perform: undo,
                      seconds: RecordingCompletionLayout.undoWindow)
            }
        }
        .recorderSurface(radius: RecordingCompletionLayout.radius)
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(EditorTheme.primaryText)
        .appControlFocusAppearance()
        .accessibilityIdentifier("recording.completion.card")
        .task(id: model.recordingURL) {
            guard card.state == .take else { return }
            await loadPreview()
        }
        .onDisappear { card.playback.unload() }
        .onChange(of: model.errorMessage) { _, _ in DispatchQueue.main.async { layoutChanged() } }
    }

    // MARK: The take

    private var take: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                DogMark(size: 17)
                Text(appLocalized("回看")).font(.appUI(size: 14, weight: .semibold)).fixedSize()
                Rectangle().fill(EditorTheme.hairline).frame(width: 1, height: 13)
                projectTitle
                    .disabled(model.isResolvingCompletedRecording)
                EditorAppearanceToggleButton()
                Button(action: save) {
                    AppLineIcon(kind: .close, size: 13).frame(width: 27, height: 27)
                }
                .buttonStyle(CompletionIconButtonStyle())
                .accessibilityLabel(appLocalized("保存并关闭")).help(appLocalized("保存并关闭"))
                .disabled(model.isResolvingCompletedRecording)
            }.padding(.bottom, 6)

            RecordedTakeReview(model: model, playback: card.playback, poster: card.thumbnail,
                               loading: loadingPreview, metadata: metadata, width: width - RecordingCompletionLayout.inset * 2)
                .disabled(model.isResolvingCompletedRecording)

            if let error = model.errorMessage, !error.isEmpty {
                ScrollView {
                    Text(error)
                        .font(.appUI(size: 12)).foregroundStyle(EditorTheme.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .frame(height: 56).padding(.horizontal, 6).padding(.top, 8)
            }

            Rectangle().fill(EditorTheme.hairline).frame(height: 1)
            ViewThatFits(in: .horizontal) {
                actions(.full)
                actions(.labels)
                actions(.compact)
                actions(.icons)
            }
            .disabled(model.isResolvingCompletedRecording)
            .padding(.top, 8)
        }
        .padding(RecordingCompletionLayout.inset)
        .frame(width: width)
    }

    @ViewBuilder
    private var projectTitle: some View {
        if let previous = titleBeforeEditing {
            EditorInlineNameField(id: model.editorSessionID, name: previous, label: "项目名称",
                draftChanged: { model.completedRecordingTitleDraft = $0 }) { value in
                if model.phase == .recordingComplete {
                    model.completedRecordingTitleDraft = value ?? previous
                }
                titleBeforeEditing = nil
            }
            .accessibilityIdentifier("recording.completion.name.field")
        } else {
            let title = model.completedRecordingTitle
            Button { titleBeforeEditing = title } label: {
                HStack(spacing: 5) {
                    Text(title).font(.appUI(size: 12, weight: .medium))
                        .lineLimit(1).truncationMode(.middle)
                    AppLineIcon(kind: .pencil, size: 12).fixedSize()
                }
                .foregroundStyle(EditorTheme.secondaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 27).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(appLocalized("点击重命名项目") + "\n" + title)
            .accessibilityLabel(appLocalized("重命名项目"))
            .accessibilityValue(title)
            .accessibilityIdentifier("recording.completion.name")
        }
    }

    /// Omit decorative icons before abbreviating localized button labels.
    private enum ActionLayout { case full, labels, compact, icons }

    private func actions(_ layout: ActionLayout) -> some View {
        let showAgainTitle = layout == .full || layout == .labels
        let buttonInset: CGFloat = layout == .full ? 9 : 7
        return HStack(spacing: 4) {
            Button(action: trash) {
                AppLineIcon(kind: .trash, size: 15)
                    .foregroundStyle(EditorTheme.secondaryText)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(CompletionIconButtonStyle())
            .help(appLocalized("移到废纸篓")).accessibilityLabel(appLocalized("移到废纸篓"))
            Button(action: anotherTake) {
                HStack(spacing: 6) {
                    if layout != .labels { AppLineIcon(kind: .refresh, size: 14) }
                    if showAgainTitle {
                        Text(appLocalized("再录一段")).font(.appUI(size: 12, weight: .medium))
                            .lineLimit(1).minimumScaleFactor(0.84)
                    }
                }
                .padding(.horizontal, showAgainTitle ? 4 : 9).frame(height: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(CompletionIconButtonStyle())
            .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: 7))
            .help(appLocalized("保留本次录制，再确认下一段的录制范围"))
            .accessibilityLabel(appLocalized("再录一段"))
            .accessibilityIdentifier("recording.completion.again")
            Spacer(minLength: 4)
            Button(action: save) {
                if layout == .icons {
                    AppLineIcon(kind: .check, size: 15).frame(width: 36)
                } else {
                    Text(model.recorderTransitionStage == .savingProject
                        ? model.recorderTransitionStage.title : appLocalized("保存项目"))
                        .lineLimit(1).minimumScaleFactor(0.8).padding(.horizontal, buttonInset)
                }
            }
            .buttonStyle(CompletionButtonStyle(primary: false))
            .help(appLocalized("保存并关闭")).accessibilityLabel(appLocalized("保存项目"))
            .accessibilityIdentifier("recording.completion.save")
            Button(action: edit) {
                HStack(spacing: 6) {
                    Text(appLocalized("进入剪辑台")).lineLimit(1).minimumScaleFactor(0.82)
                    if layout == .full { AppLineIcon(kind: .arrowRight, size: 12) }
                }
                .padding(.horizontal, buttonInset)
            }
            .buttonStyle(CompletionButtonStyle(primary: true))
            .accessibilityIdentifier("recording.completion.edit")
        }
    }

    // MARK: The strip after a choice

    private func strip(title: String, detail: String, dimmed: Bool, action: String,
                       perform: @escaping () -> Void, seconds: TimeInterval) -> some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 4, style: .continuous).fill(EditorTheme.controlWell)
                if let image = card.thumbnail {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                }
            }
            .frame(width: 52, height: 29)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(EditorTheme.hairline, lineWidth: 1))
            .opacity(dimmed ? 0.5 : 1)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.appUI(size: 14, weight: .semibold))
                Text(detail).font(.appUI(size: 12)).foregroundStyle(EditorTheme.tertiaryText)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 4)
            Button(action: perform) { Text(action).padding(.horizontal, 12) }
                .buttonStyle(CompletionButtonStyle(primary: false, height: 30))
                .fixedSize()
        }
        .padding(.leading, 10).padding(.trailing, 6).padding(.vertical, 8)
        .frame(width: RecordingCompletionLayout.stripWidth)
        .overlay(alignment: .bottomLeading) { CompletionCountdown(seconds: seconds) }
        .transition(.opacity)
    }

    private var metadata: String {
        var values: [String] = []
        if let duration, duration.isFinite {
            let seconds = Int(max(duration, 0))
            values.append(String(format: "%02d:%02d", seconds / 60, seconds % 60))
        }
        if let dimensions {
            values.append("\(Int(dimensions.width.rounded())) × \(Int(dimensions.height.rounded()))")
        }
        return values.joined(separator: " · ")
    }

    @MainActor
    private func loadPreview() async {
        guard model.recordingURL != nil else { return }
        card.thumbnail = nil
        duration = nil
        dimensions = nil
        loadingPreview = true
        guard let url = model.recordingURL else { loadingPreview = false; return }
        let asset = AVURLAsset(url: url)
        do {
            let loadedDuration = try await asset.load(.duration).seconds
            if let track = try await asset.loadTracks(withMediaType: .video).first {
                let size = try await track.load(.naturalSize)
                let transform = try await track.load(.preferredTransform)
                let rect = CGRect(origin: .zero, size: size).applying(transform)
                try Task.checkCancellation()
                dimensions = CGSize(width: abs(rect.width), height: abs(rect.height))
            }
            duration = loadedDuration
            let frame = try await RecordingCompletionPreviewRequest(asset: asset).load()
            try Task.checkCancellation()
            card.thumbnail = frame
        } catch is CancellationError { return }
        catch { /* A missing thumbnail must never block saving or editing. */ }
        guard !Task.isCancelled else { return }
        loadingPreview = false
        layoutChanged()
    }
}

/// A hairline that drains while the strip waits.
private struct CompletionCountdown: View {
    let seconds: TimeInterval
    @State private var remaining: CGFloat = 1

    var body: some View {
        GeometryReader { proxy in
            Rectangle().fill(EditorTheme.tertiaryText.opacity(0.5))
                .frame(width: proxy.size.width * remaining, height: 2)
                .frame(maxHeight: .infinity, alignment: .bottom)
        }
        .frame(height: 2)
        .allowsHitTesting(false)
        .onAppear {
            remaining = 1
            withAnimation(.linear(duration: seconds)) { remaining = 0 }
        }
    }
}

/// Keep the edit action prominent in the compact review footer.
private struct CompletionButtonStyle: ButtonStyle {
    let primary: Bool
    var height: CGFloat = 32
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.appUI(size: 13, weight: .semibold))
            .foregroundStyle(primary ? EditorTheme.onAccentFill : EditorTheme.primaryText)
            .frame(height: height)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(primary ? EditorTheme.accent : EditorTheme.controlWell))
            .opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1) : 0.5)
            .contentShape(Rectangle())
    }
}

private struct CompletionIconButtonStyle: ButtonStyle {
    @State private var hovered = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(EditorTheme.controlWell.opacity(hovered || configuration.isPressed ? 1 : 0)))
            .onHover { hovered = $0 }
    }
}

/// One bounded still-frame decode; the generator is isolated to this request.
private final class RecordingCompletionPreviewRequest: @unchecked Sendable {
    private let generator: AVAssetImageGenerator

    init(asset: AVAsset) {
        generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 540)
    }

    func load() async throws -> CGImage {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await generator.image(at: .zero).image
        } onCancel: {
            self.generator.cancelAllCGImageGeneration()
        }
    }
}
