import AppKit
import SwiftUI

@MainActor
enum AgentAttachmentPasteboard {
    enum Content {
        case files([URL])
        case image(NSImage)
    }

    static func read(_ pasteboard: NSPasteboard) -> Content? {
        let supported = AgentChatModel.imageExtensions.union(AgentChatModel.textExtensions)
        let allFileURLs = (pasteboard.readObjects(forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []).filter(\.isFileURL)
        if !allFileURLs.isEmpty {
            let matching = allFileURLs.filter { supported.contains($0.pathExtension.lowercased()) }
            return matching.isEmpty ? nil : .files(matching)
        }
        let types = Set(pasteboard.types ?? [])
        let hasRichText = types.contains(.rtf) || types.contains(.rtfd) || types.contains(.html)
        if hasRichText && !types.contains(.png) {
            return nil
        }
        guard types.contains(.png) || types.contains(.tiff) else { return nil }
        if let image = NSImage(pasteboard: pasteboard) { return .image(image) }
        return nil
    }
}

struct AgentComposerInputBridge: NSViewRepresentable {
    let isFocused: Bool
    let onSubmit: @MainActor () -> Void
    let onPaste: @MainActor () -> Bool

    func makeNSView(context: Context) -> AgentComposerInputAnchor { AgentComposerInputAnchor() }
    func updateNSView(_ view: AgentComposerInputAnchor, context: Context) {
        view.isFocused = isFocused
        view.onSubmit = onSubmit
        view.onPaste = onPaste
    }
    static func dismantleNSView(_ view: AgentComposerInputAnchor, coordinator: ()) { view.invalidate() }
}

final class AgentComposerInputAnchor: NSView {
    var isFocused = false
    var onSubmit: @MainActor () -> Void = {}
    var onPaste: @MainActor () -> Bool = { false }
    private var monitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var acceptsFirstResponder: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        invalidate()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                guard let self else { return false }
                return self.handle(event) == nil
            }
            return consumed ? nil : event
        }
    }

    func invalidate() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    func handle(_ event: NSEvent) -> NSEvent? {
        guard event.type == .keyDown, isFocused, !isHiddenOrHasHiddenAncestor,
              let window, event.window === window,
              let editor = window.firstResponder as? NSTextView, editor.isEditable,
              convert(bounds.intersection(visibleRect), to: nil).intersects(
                editor.convert(editor.bounds.intersection(editor.visibleRect), to: nil)) else { return event }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if event.keyCode == 36 || event.keyCode == 76 {
            guard !editor.hasMarkedText() else { return event }
            if modifiers == [.shift] || modifiers == [.option] {
                editor.insertText("\n", replacementRange: editor.selectedRange())
                return nil
            }
            if modifiers.isEmpty {
                if !event.isARepeat { onSubmit() }
                return nil
            }
        }
        let isPasteKey = event.keyCode == 9 || event.charactersIgnoringModifiers?.lowercased() == "v"
        if isPasteKey, modifiers == [.command] {
            return onPaste() ? nil : event
        }
        return event
    }
}
