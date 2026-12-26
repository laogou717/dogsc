import AppKit
import Carbon
import RecorderCore

/// Reduce the event to an anonymous stroke or an existing shortcut hint
/// immediately. Never request characters, layouts, field values or selection.
enum KeyboardBeat {
    static func inRecording(_ timestamp: Double, since start: Double?, secure: Bool) -> Bool {
        guard let start, !secure, timestamp.isFinite else { return false }
        return timestamp >= start
    }

    static func candidate(flags: NSEvent.ModifierFlags, isRepeat: Bool, key: Int) -> KeyboardActivity? {
        guard !isRepeat else { return nil }
        if flags.contains(.command) {
            guard flags.intersection([.option, .control]).isEmpty else { return .command }
            if key == kVK_ANSI_Z { return flags.contains(.shift) ? .redo : .undo }
            guard !flags.contains(.shift) else { return .command }
            switch key {
            case kVK_ANSI_C: return .copy
            case kVK_ANSI_X: return .cut
            case kVK_ANSI_V: return .paste
            case kVK_ANSI_A: return .selectAll
            case kVK_ANSI_F: return .find
            case kVK_ANSI_S: return .save
            default: return .command
            }
        }
        guard flags.intersection([.control, .function]).isEmpty else { return nil }
        switch key {
        case kVK_Tab, kVK_Escape, kVK_Return, kVK_ANSI_KeypadEnter, kVK_Delete, kVK_ForwardDelete,
             kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_Home, kVK_End,
             kVK_PageUp, kVK_PageDown, kVK_Help, kVK_JIS_Eisu, kVK_JIS_Kana:
            return nil
        default: return .typing
        }
    }

    enum Focus {
        case editable, other, secure, unavailable

        func accepts(_ activity: KeyboardActivity) -> Bool {
            self != .secure && self != .unavailable && (activity != .typing || self == .editable)
        }

        private static let textRoles = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]

        static func classify(role: String?, subrole: String?, enabled: Bool?, editable: Bool?,
                             writableText: Bool, webEditor: Bool) -> Self {
            if subrole == kAXSecureTextFieldSubrole || role == kAXSecureTextFieldSubrole { return .secure }
            guard let role else { return .unavailable }
            guard enabled != false, editable != false else { return .other }
            // Chromium also reports AXEditableAncestor for readonly inputs.
            // For text fields the control's own writability takes precedence.
            if textRoles.contains(role) { return editable == true || writableText ? .editable : .other }
            let customEditor = role == kAXGroupRole || role == "AXWebArea"
            return webEditor || (customEditor && editable == true) ? .editable : .other
        }

        /// Chromium initializes its accessibility tree on demand. Reading
        /// the application role is sufficient, without changing any setting.
        static func prepare(in pid: pid_t) {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.045)
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(app, kAXRoleAttribute as CFString, &role)
        }

        /// Query only the focused control's metadata, off the recording UI
        /// thread. A missing or read-only editor isn't evidence of typing.
        static func current(in pid: pid_t) -> Self {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.045)
            var focused: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
                  let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return .unavailable }
            return inspect(focused as! AXUIElement, allowAncestor: true)
        }

        private static func inspect(_ element: AXUIElement, allowAncestor: Bool) -> Self {
            AXUIElementSetMessagingTimeout(element, 0.045)
            let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXEnabledAttribute,
                              "AXEditable", kAXIsEditableAttribute, kAXEditableAncestorAttribute,
                              "AXReadOnly", "AXProtectedContent"]
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &values) == .success,
                  let items = values as? [AnyObject], items.count == attributes.count,
                  let role = items[0] as? String else { return .unavailable }
            let subrole = items[1] as? String
            if subrole == kAXSecureTextFieldSubrole || role == kAXSecureTextFieldSubrole ||
                items[7] as? Bool == true { return .secure }
            if items[2] as? Bool == false || items[6] as? Bool == true { return .other }
            let editable = (items[3] as? Bool) ?? (items[4] as? Bool)
            let hasAncestor = CFGetTypeID(items[5]) == AXUIElementGetTypeID()
            var webEditor = false
            if allowAncestor, hasAncestor, !textRoles.contains(role),
               !CFEqual(element, items[5]) {
                // A nested web view can focus a child of the actual editor.
                // Check one explicit editing ancestor only, never its value.
                let ancestor = inspect(items[5] as! AXUIElement, allowAncestor: false)
                if ancestor == .secure || ancestor == .unavailable { return ancestor }
                webEditor = ancestor == .editable
            }
            var writable = DarwinBoolean(false)
            if editable == nil, textRoles.contains(role) || hasAncestor {
                AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &writable)
                if hasAncestor, writable.boolValue { webEditor = true }
            }
            return classify(role: role, subrole: subrole, enabled: items[2] as? Bool,
                            editable: editable, writableText: writable.boolValue, webEditor: webEditor)
        }
    }
}

@MainActor
final class RecordingKeyboardHints {
    private let windowID: CGWindowID?
    private let captureFrame: CGRect
    private let buffer: PointerEventBuffer
    private let signal: RecordingKeyboardSignal
    private let focusQueue = DispatchQueue(label: "cn.laogou.dogsc.recording.input-focus", qos: .userInitiated)
    typealias InstallMonitor = @MainActor (@escaping @MainActor (NSEvent) -> Void) -> (() -> Void)?
    private var removeMonitor: (() -> Void)?
    private var activeSince: Double?

    init(windowID: CGWindowID?, captureFrame: CGRect, buffer: PointerEventBuffer, signal: RecordingKeyboardSignal) {
        self.windowID = windowID
        self.captureFrame = captureFrame
        self.buffer = buffer
        self.signal = signal
    }

    // Only installed during a user-enabled recording. AppKit delivers this
    // callback on the main thread and excludes our own windows.
    private static func observe(_ handler: @escaping @MainActor (NSEvent) -> Void) -> (() -> Void)? {
        guard let monitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .leftMouseDown], handler: { event in
            MainActor.assumeIsolated { handler(event) }
        }) else { return nil }
        return { NSEvent.removeMonitor(monitor) }
    }

    func start(at time: Double, install: InstallMonitor = observe) {
        guard removeMonitor == nil else { return }
        signal.clear()
        signal.enabled = true
        guard AXIsProcessTrusted() else { signal.unavailable(.accessibility); return }
        guard let remove = install({ [weak self] event in self?.receive(event) }) else {
            signal.unavailable(.monitor)
            return
        }
        removeMonitor = remove
        activeSince = time
        prepareFocus()
    }

    private func prepareFocus() {
        guard activeSince != nil, !IsSecureEventInputEnabled(),
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier, pid != getpid() else { return }
        focusQueue.async { [windowID, captureFrame] in
            guard !IsSecureEventInputEnabled(),
                  Self.recordedWindow(of: pid, windowID: windowID, in: captureFrame) != nil else { return }
            KeyboardBeat.Focus.prepare(in: pid)
        }
    }

    func pause() {
        activeSince = nil
        removeMonitor?()
        removeMonitor = nil
    }

    func refreshSignal(at time: Double) {
        signal.update(at: time, recorded: false, secureInput: activeSince != nil && IsSecureEventInputEnabled())
    }

    isolated deinit {
        removeMonitor?()
    }

    private func receive(_ event: NSEvent) {
        // A click can focus a new browser before the first stroke arrives.
        // It may warm up accessibility but can never create an input marker.
        if event.type == .leftMouseDown { prepareFocus(); return }
        let instant = event.timestamp
        guard event.type == .keyDown, let activeSince,
              KeyboardBeat.inRecording(instant, since: activeSince, secure: IsSecureEventInputEnabled()),
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier, pid != getpid(),
              let beat = KeyboardBeat.candidate(flags: event.modifierFlags, isRepeat: event.isARepeat,
                                                key: Int(event.keyCode)) else { return }
        confirm(beat, at: instant, pid: pid, since: activeSince)
    }

    private func confirm(_ beat: KeyboardActivity, at instant: Double, pid: pid_t, since start: Double,
                         retryWindow: CGWindowID? = nil) {
        // Only an anonymous candidate crosses the queue boundary. Keep the
        // physical press time even if accessibility responds a frame later.
        focusQueue.async { [weak self, windowID, captureFrame] in
            guard !IsSecureEventInputEnabled(),
                  let front = Self.recordedWindow(of: pid, windowID: windowID, in: captureFrame),
                  retryWindow == nil || retryWindow == front else { return }
            let focus = KeyboardBeat.Focus.current(in: pid)
            if focus == .unavailable, retryWindow == nil { KeyboardBeat.Focus.prepare(in: pid) }
            Task { @MainActor [weak self] in
                // Only a temporarily missing focus can be retried. Never
                // promote a known read-only field, button or secure input.
                if focus == .unavailable, retryWindow == nil {
                    try? await Task.sleep(for: .milliseconds(80))
                }
                guard let self, self.activeSince == start, !IsSecureEventInputEnabled(),
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                if focus == .unavailable {
                    if retryWindow == nil {
                        self.confirm(beat, at: instant, pid: pid, since: start, retryWindow: front)
                    } else {
                        self.signal.unconfirmed(at: ProcessInfo.processInfo.systemUptime)
                    }
                } else if focus.accepts(beat), self.buffer.recordInput(beat, timestamp: instant) {
                    self.signal.update(at: ProcessInfo.processInfo.systemUptime, recorded: true)
                }
            }
        }
    }

    // Consult the frontmost ordinary window of the active app only on a
    // beat. A parked cursor is not evidence of where someone is typing.
    nonisolated private static func recordedWindow(of pid: pid_t, windowID: CGWindowID?, in frame: CGRect) -> CGWindowID? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                  kCGNullWindowID) as? [[String: Any]]
        let front = windows?.first {
            ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid &&
            ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 &&
            (($0[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 0) > 0.01
        }
        let number = (front?[kCGWindowNumber as String] as? NSNumber)?.uint32Value
        let bounds = (front?[kCGWindowBounds as String] as? NSDictionary).flatMap {
            CGRect(dictionaryRepresentation: $0 as CFDictionary)
        }
        return includesFocus(windowID: windowID, in: frame, frontID: number,
                             bounds: bounds, mainDisplayHeight: CGDisplayBounds(CGMainDisplayID()).height) ? number : nil
    }

    nonisolated static func includesFocus(windowID: CGWindowID?, in frame: CGRect, frontID: CGWindowID?,
                              bounds: CGRect?, mainDisplayHeight: CGFloat) -> Bool {
        if let windowID { return frontID == windowID }
        // If the focused app has no visible window, a pointer left in the
        // recording is not enough to attribute input from another display.
        guard let bounds else { return false }
        let visible = CGRect(x: bounds.minX, y: mainDisplayHeight - bounds.maxY,
                             width: bounds.width, height: bounds.height)
        return !frame.intersection(visible).isEmpty
    }
}

/// Transient feedback for the recorder. No key, timestamp or text is
/// published through the model, and the indicator never enters the movie.
@MainActor @Observable
final class RecordingKeyboardSignal {
    enum Issue { case accessibility, monitor, focus }
    var enabled = false
    private(set) var lit = false
    private(set) var secureInput = false
    private(set) var issue: Issue?
    @ObservationIgnored private var until = 0.0
    @ObservationIgnored private var focusNoticeUntil = 0.0

    func unavailable(_ reason: Issue) {
        clear()
        issue = reason
    }

    func unconfirmed(at now: TimeInterval) {
        guard enabled, !secureInput else { return }
        until = 0
        lit = false
        focusNoticeUntil = now + 2
        issue = .focus
    }

    func update(at now: TimeInterval, recorded: Bool, secureInput: Bool = false) {
        if self.secureInput != secureInput { self.secureInput = secureInput }
        if issue == .focus && (secureInput || recorded || now >= focusNoticeUntil) { issue = nil }
        if secureInput { until = 0 }
        else if recorded { until = now + 0.56 }
        let next = enabled && now < until
        if lit != next { lit = next }
    }

    func clear() {
        until = 0
        issue = nil
        focusNoticeUntil = 0
        secureInput = false
        lit = false
    }
}
