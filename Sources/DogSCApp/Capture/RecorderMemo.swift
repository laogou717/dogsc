import AppKit
import QuartzCore
import SwiftUI

/// Local scratch text belongs to the recorder, not the recorded project.
/// Debounce typing, then flush on hide/termination so closing never loses a draft.
@MainActor
final class RecorderMemoStore: ObservableObject {
    private enum Key {
        static let text = "recorder.memo.text"
        static let fontSize = "recorder.memo.font-size"
        static let opacity = "recorder.memo.background-opacity"
        static let speed = "recorder.memo.speed"
        static let lineCount = "cameraStudio.prompter.lineCount"
    }

    @Published var text: String { didSet { scheduleSave() } }
    @Published var fontSize: Double { didSet { scheduleSave() } }
    @Published var opacity: Double { didSet { scheduleSave() } }
    @Published var isScrolling = false
    @Published var speed: Double {
        didSet { defaults.set(speed, forKey: Key.speed) }
    }
    static let speeds: [Double] = [0.3, 0.5, 0.75, 1, 1.25, 1.5, 2, 2.5]
    @Published var lineCount: Int { didSet { defaults.set(lineCount, forKey: Key.lineCount) } }
    private let defaults: UserDefaults
    private var pendingSave: Task<Void, Never>?
    private var hasChanges = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let savedText = defaults.string(forKey: Key.text) ?? ""
        text = savedText
        let rate = defaults.double(forKey: Key.speed)
        speed = Self.speeds.contains(rate) ? rate : 1
        let savedSize = defaults.object(forKey: Key.fontSize) as? Double ?? 22
        let savedOpacity = defaults.object(forKey: Key.opacity) as? Double ?? 0.92
        fontSize = savedSize.isFinite ? min(max(savedSize, 16), 40) : 22
        opacity = savedOpacity.isFinite ? min(max(savedOpacity, 0.55), 1) : 0.92
        let legacyKey = "cameraStudio.prompter.nextLine"
        let savedCount = defaults.integer(forKey: Key.lineCount)
        if (1...3).contains(savedCount) {
            lineCount = savedCount
        } else {
            lineCount = (defaults.object(forKey: legacyKey) as? Bool) == false ? 1 : 3
        }
        if defaults.object(forKey: legacyKey) != nil {
            defaults.set(lineCount, forKey: Key.lineCount)
            defaults.removeObject(forKey: legacyKey)
        }
    }

    private func scheduleSave() {
        hasChanges = true
        pendingSave?.cancel()
        pendingSave = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            self?.save()
        }
    }

    func save() {
        pendingSave?.cancel()
        pendingSave = nil
        guard hasChanges else { return }
        hasChanges = false
        defaults.set(text, forKey: Key.text)
        defaults.set(fontSize, forKey: Key.fontSize)
        defaults.set(opacity, forKey: Key.opacity)
    }
}

@MainActor
final class RecorderMemoController: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = RecorderMemoController()
    @Published private(set) var isVisible = false
    let store: RecorderMemoStore
    private let defaults: UserDefaults
    private var panel: RecorderMemoPanel?
    private var screenObserver: NSObjectProtocol?
    private let openKey = "recorder.memo.open"
    private let frameKey = "recorder.memo.frame"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        store = RecorderMemoStore(defaults: defaults)
        super.init()
    }

    func toggle(relativeTo owner: NSWindow) {
        if isVisible { hide() } else {
            defaults.set(true, forKey: openKey)
            show(relativeTo: owner)
        }
    }

    private func show(relativeTo owner: NSWindow) {
        RecorderPopoverPresenter.shared.dismiss()
        let panel = panel ?? makePanel()
        let savedFrame = defaults.string(forKey: frameKey).map(NSRectFromString)
        let screen = savedFrame.flatMap { frame in
            NSScreen.screens.first { $0.visibleFrame.contains(NSPoint(x: frame.midX, y: frame.midY)) }
        } ?? owner.screen ?? NSScreen.main
        guard let screen else { return }
        let safe = screen.visibleFrame.insetBy(dx: 12, dy: 12)
        let proposed: NSRect
        if let savedFrame, savedFrame.width.isFinite, savedFrame.height.isFinite,
           savedFrame.minX.isFinite, savedFrame.minY.isFinite,
           savedFrame.width >= 280, savedFrame.height >= 240 {
            proposed = savedFrame
        } else {
            let size = NSSize(width: 390, height: 420)
            let above = owner.frame.maxY + 14
            let y = above + size.height <= safe.maxY ? above : owner.frame.minY - size.height - 14
            proposed = NSRect(x: owner.frame.maxX - size.width, y: y, width: size.width, height: size.height)
        }
        fit(panel, proposed: proposed, safe: safe)
        panel.level = CaptureWindowLevelPolicy.level(for: .recorderMemo)
        // Independent window: no child-window link, no outside-click dismissal,
        // and showing it does not activate the app or take the typing focus.
        panel.orderFrontRegardless()
        isVisible = true
        animateRecorderOverlayIn(panel)
    }

    private func makePanel() -> RecorderMemoPanel {
        let panel = RecorderMemoPanel(contentRect: NSRect(x: 0, y: 0, width: 390, height: 420),
            styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.appearance = nil
        appLocalizeWindowTitle(panel, "提词器")
        panel.identifier = NSUserInterfaceItemIdentifier("recorder.memo.window")
        // CaptureSurfaceFilter excludes this process's helper windows, including
        // memos opened mid-recording. Other recorders may capture the memo.
        panel.sharingType = .readOnly
        panel.onClose = { [weak self] in self?.hide() }
        panel.onMoveEnded = { [weak self] in
            self?.constrainToScreen()
            self?.saveFrame()
        }
        panel.contentViewController = NSHostingController(rootView:
            RecorderMemoView(store: store, onClose: { [weak self] in self?.hide() })
                .appControlFocusAppearance())
        panel.delegate = self
        self.panel = panel
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.constrainToScreen() }
        }
        return panel
    }

    func hide() {
        defaults.set(false, forKey: openKey)
        suspend()
    }

    func suspend() {
        store.isScrolling = false
        guard isVisible else { return }
        store.save()
        saveFrame()
        panel?.orderOut(nil)
        isVisible = false
    }

    func restoreIfNeeded(relativeTo owner: NSWindow) {
        guard !isVisible, defaults.bool(forKey: openKey) else { return }
        show(relativeTo: owner)
    }

    func resumeAfterPhaseChange(_ phase: AppPhase, isSelectingSource: Bool, relativeTo owner: NSWindow) {
        guard phase == .recording || (phase == .setup && !isSelectingSource) else { return }
        restoreIfNeeded(relativeTo: owner)
    }

    func shutdown() {
        store.save()
        suspend()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        panel?.delegate = nil
        panel?.contentViewController = nil
        panel?.close()
        panel = nil
    }

    private var frameSaveTask: Task<Void, Never>?

    func windowDidMove(_ notification: Notification) { scheduleSaveFrame() }
    func windowDidEndLiveResize(_ notification: Notification) {
        constrainToScreen()
        saveFrame()
    }
    func windowDidResignKey(_ notification: Notification) { store.save() }
    func windowShouldClose(_ sender: NSWindow) -> Bool { hide(); return false }

    private func scheduleSaveFrame() {
        frameSaveTask?.cancel()
        frameSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self?.saveFrame()
        }
    }

    private func saveFrame() {
        frameSaveTask?.cancel()
        frameSaveTask = nil
        guard let panel else { return }
        defaults.set(NSStringFromRect(panel.frame), forKey: frameKey)
    }

    private func constrainToScreen() {
        guard let panel, let screen = panel.screen ?? NSScreen.main else { return }
        fit(panel, proposed: panel.frame, safe: screen.visibleFrame.insetBy(dx: 12, dy: 12))
    }

    private func fit(_ panel: NSWindow, proposed: NSRect, safe: NSRect) {
        let minSize = NSSize(width: min(300, safe.width), height: min(280, safe.height))
        panel.contentMinSize = minSize
        panel.contentMaxSize = NSSize(width: min(760, safe.width), height: min(1000, safe.height))
        let width = min(max(proposed.width, minSize.width), panel.contentMaxSize.width)
        let height = min(max(proposed.height, minSize.height), panel.contentMaxSize.height)
        panel.setFrame(NSRect(x: min(max(proposed.minX, safe.minX), safe.maxX - width),
            y: min(max(proposed.minY, safe.minY), safe.maxY - height), width: width, height: height), display: true)
    }
}

private final class RecorderMemoPanel: NSPanel {
    var onClose: (() -> Void)?
    var onMoveEnded: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onClose?() }
    override func performClose(_ sender: Any?) { onClose?() }
}

struct RecorderMemoButton: View {
    var size: CGFloat = 36
    @ObservedObject private var memo = RecorderMemoController.shared
    var body: some View {
        ZStack {
            if memo.isVisible {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(EditorTheme.selectionWash).padding(1).transition(.scale(scale: 0.6).combined(with: .opacity))
            }
            RecorderGlyph(.note, 15)
                .foregroundStyle(memo.isVisible ? EditorTheme.primaryText : EditorTheme.secondaryText)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
            RecorderActionTrigger(action: WindowCoordinator.toggleRecorderMemo,
                accessibilityLabel: appLocalized(memo.isVisible ? "收起提词器" : "打开提词器"),
                accessibilityIdentifier: "recorder.memo.toggle", cornerRadius: size / 2, highlightOpacity: 0.05)
        }
        .frame(width: size, height: size)
        .animation(RecorderMotion.quick, value: memo.isVisible)
        .help(appLocalized("提词器"))
    }
}

/// A sheet of notes and nothing else. The few controls it needs are glyphs
/// along the top edge; the words on it are the user's.
private struct RecorderMemoView: View {
    @ObservedObject var store: RecorderMemoStore
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button {
                    store.isScrolling.toggle()
                } label: {
                    RecorderGlyph(store.isScrolling ? .pause : .play, 14)
                        .foregroundStyle(EditorTheme.onAccentFill)
                        .frame(width: 26, height: 26)
                        .background(EditorTheme.accent, in: Circle())
                }
                .buttonStyle(RecorderPlainPressButtonStyle())
                .disabled(store.text.isEmpty)
                .opacity(store.text.isEmpty ? 0.4 : 1)
                .help(appLocalized(store.isScrolling ? "暂停滚动" : "开始滚动"))
                .accessibilityLabel(appLocalized(store.isScrolling ? "暂停滚动" : "开始滚动"))
                .padding(.horizontal, 5)
                EditorActionMenu(title: "滚动速度", items: RecorderMemoStore.speeds.map { speed in
                    .action(speed.formatted() + "×", isOn: speed == store.speed) { store.speed = speed }
                }) {
                    Text(store.speed.formatted() + "×")
                        .font(.appUI(size: 12, weight: .semibold)).monospacedDigit()
                        .frame(width: 46, height: 30)
                }
                // The empty stretch of the bar is the handle the sheet moves by.
                Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay { RecorderMemoWindowHandle(resizes: false) }
                control("textformat.size.smaller", title: "缩小提词器字号", enabled: store.fontSize > 16) {
                    store.fontSize = max(16, store.fontSize - 2)
                }
                control("textformat.size.larger", title: "放大提词器字号", enabled: store.fontSize < 40) {
                    store.fontSize = min(40, store.fontSize + 2)
                }
                EditorSlider(value: $store.opacity, range: 0.55...1, resetValue: 0.92,
                             formatValue: { $0.formatted(.percent.precision(.fractionLength(0))) })
                    .frame(width: 58).padding(.horizontal, 8)
                    .accessibilityLabel("提词器背景不透明度")
                control("xmark", title: "收起提词器", action: onClose)
            }
            .frame(height: 44)
            .padding(.horizontal, 6)
            Rectangle().fill(EditorTheme.hairline).frame(height: 0.5).padding(.horizontal, 14)

            ZStack(alignment: .topLeading) {
                RecorderMemoTextView(text: $store.text, fontSize: store.fontSize, scrollScript: store)
                if store.text.isEmpty {
                    Text(appLocalized("写下或粘贴要讲的内容…"))
                        .font(.system(size: store.fontSize)).foregroundStyle(EditorTheme.tertiaryText)
                        .padding(.horizontal, 16).padding(.vertical, 14)
                        .allowsHitTesting(false)
                }
            }
            .padding(.horizontal, 6).padding(.bottom, 10)
        }
        .foregroundStyle(EditorTheme.primaryText)
        // Only the sheet fades. Fading the entire NSWindow would also wash out text.
        .background(EditorTheme.panelRaised.opacity(store.opacity), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(alignment: .bottomTrailing) {
            // An invisible corner still resizes; nothing is drawn for it.
            Color.clear.frame(width: 18, height: 18)
                .overlay { RecorderMemoWindowHandle(resizes: true) }
        }
        .accessibilityIdentifier("recorder.memo.content")
    }

    private func control(_ symbol: String, title: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            EditorSymbol(symbol, size: symbol.hasPrefix("textformat") ? 18 : 14)
                .foregroundStyle(EditorTheme.secondaryText)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 30, height: 30)
        }
        .buttonStyle(RecorderCirclePressStyle()).disabled(!enabled).opacity(enabled ? 1 : 0.35)
        .help(appLocalized(title))
        .accessibilityLabel(appLocalized(title))
    }
}

/// NSTextView supplies IME, plain-text paste, native undo and smooth scrolling.
/// Updating settings never replaces text or selection during marked-text input.
struct RecorderMemoTextView: NSViewRepresentable {
    @Environment(\.locale) private var locale
    @Binding var text: String
    let fontSize: Double
    var initialOffset: Int? = nil
    var onCursorChange: ((Int) -> Void)? = nil
    var scrollScript: RecorderMemoStore? = nil

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = MemoScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let view = MemoTextView(frame: .zero)
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.textContainerInset = NSSize(width: 14, height: 14)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textColor = SkyInk.title
        view.insertionPointColor = SkyInk.title
        view.focusRingType = .none
        view.setAccessibilityLabel(appLocalized("提词器文稿"))
        view.string = text
        view.delegate = context.coordinator
        scroll.documentView = view
        context.coordinator.onCursorChange = onCursorChange
        if let initialOffset {
            let range = NSRange(location: min(max(0, initialOffset), (text as NSString).length), length: 0)
            view.setSelectedRange(range)
            DispatchQueue.main.async { [weak view] in
                guard let view else { return }
                view.window?.makeFirstResponder(view)
                view.scrollRangeToVisible(view.selectedRange())
            }
        }
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        _ = locale
        context.coordinator.text = $text
        context.coordinator.onCursorChange = onCursorChange
        guard let view = scroll.documentView as? NSTextView else { return }
        view.setAccessibilityLabel(appLocalized("提词器文稿"))
        view.isEditable = true
        view.isSelectable = true
        if view.string != text, !view.hasMarkedText() { view.string = text }
        if view.font?.pointSize != CGFloat(fontSize) {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = fontSize * 0.35
            paragraph.paragraphSpacing = fontSize * 0.5
            view.font = .systemFont(ofSize: fontSize)
            view.defaultParagraphStyle = paragraph
            view.textStorage?.addAttribute(.paragraphStyle, value: paragraph,
                range: NSRange(location: 0, length: (view.string as NSString).length))
        }
        (scroll as? MemoScrollView)?.synchronize(with: scrollScript)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        (scroll as? MemoScrollView)?.stopClock()
    }
    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        var onCursorChange: ((Int) -> Void)?
        init(text: Binding<String>) { self.text = text }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            (view.enclosingScrollView as? MemoScrollView)?.pauseScript()
            text.wrappedValue = view.string
        }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            onCursorChange?(view.selectedRange().location)
        }
    }

    final class MemoTextView: NSTextView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        // The recorder hides its editor menu. Keep standard text commands
        // local to the focused memo instead of relying on those hidden items.
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self, event.type == .keyDown,
                  let key = event.charactersIgnoringModifiers?.lowercased()
            else { return super.performKeyEquivalent(with: event) }
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if modifiers == [.command, .shift], key == "z" {
                if let manager = undoManager, manager.canRedo {
                    manager.redo()
                    didChangeText()
                }
                return true
            }
            guard modifiers == [.command] else { return super.performKeyEquivalent(with: event) }
            switch key {
            case "a": selectAll(nil)
            case "c": copy(nil)
            case "x": cut(nil)
            case "v": pasteAsPlainText(nil)
            case "z":
                if let manager = undoManager, manager.canUndo {
                    manager.undo()
                    didChangeText()
                }
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            // Refresh glyph attributes and caret without replacing the text,
            // selection or IME marked range.
            textColor = SkyInk.title
            insertionPointColor = SkyInk.title
            needsDisplay = true
        }
    }

    final class MemoScrollView: NSScrollView {
        private weak var script: RecorderMemoStore?
        private var clock: CADisplayLink?
        private var lastFrame: CFTimeInterval?
        private var position: CGFloat = 0

        func synchronize(with script: RecorderMemoStore?) {
            self.script = script
            guard script?.isScrolling == true, let window else { stopClock(); return }
            guard clock == nil else { return }
            position = contentView.bounds.minY
            if position >= limit - 0.5 { position = 0 }
            let link = window.displayLink(target: self, selector: #selector(advance(_:)))
            link.add(to: .main, forMode: .common)
            clock = link
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            synchronize(with: script)
        }

        override func scrollWheel(with event: NSEvent) {
            pauseScript()
            super.scrollWheel(with: event)
        }

        func pauseScript() {
            stopClock()
            if script?.isScrolling == true { script?.isScrolling = false }
        }

        func stopClock() {
            clock?.invalidate()
            clock = nil
            lastFrame = nil
        }

        private var limit: CGFloat { max(0, (documentView?.frame.height ?? 0) - contentSize.height) }

        // Keep the sub-pixel remainder outside AppKit, which rounds scroll
        // positions. No text layout or SwiftUI updates happen per frame.
        @objc private func advance(_ sender: CADisplayLink) {
            guard let script, script.isScrolling, window?.isVisible == true else { pauseScript(); return }
            let now = sender.timestamp
            let seconds = min(0.08, max(0, now - (lastFrame ?? now)))
            lastFrame = now
            let bottom = limit
            position = min(bottom, position + seconds * script.speed * script.fontSize * 0.85)
            let origin = NSPoint(x: 0, y: position)
            contentView.scroll(to: origin)
            reflectScrolledClipView(contentView)
            if position >= bottom { pauseScript() }
        }

        override func layout() {
            super.layout()
            guard let view = documentView as? NSTextView else { return }
            let viewport = contentSize
            if view.frame.width != viewport.width || view.minSize.height != viewport.height {
                view.minSize = NSSize(width: 0, height: viewport.height)
                view.setFrameSize(NSSize(width: viewport.width, height: max(view.frame.height, viewport.height)))
            }
        }
    }
}

private struct RecorderMemoWindowHandle: NSViewRepresentable {
    let resizes: Bool
    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) { view.resizes = resizes }

    final class Handle: NSView {
        var resizes = false
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            if !resizes {
                window.performDrag(with: event)
                (window as? RecorderMemoPanel)?.onMoveEnded?()
                return
            }
            let start = NSEvent.mouseLocation
            let frame = window.frame
            // Native event tracking ends on mouse-up; no display link or timer.
            while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
                if next.type == .leftMouseUp { break }
                let point = NSEvent.mouseLocation
                let width = min(max(frame.width + point.x - start.x, window.contentMinSize.width), window.contentMaxSize.width)
                let height = min(max(frame.height + start.y - point.y, window.contentMinSize.height), window.contentMaxSize.height)
                window.setFrame(NSRect(x: frame.minX, y: frame.maxY - height, width: width, height: height), display: true)
            }
            window.delegate?.windowDidEndLiveResize?(Notification(name: NSWindow.didEndLiveResizeNotification, object: window))
        }
    }
}
