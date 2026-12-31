import AppKit
import SwiftUI

@MainActor
final class EditorTextInputRegion {
    weak var view: NSView?

    func contains(_ event: NSEvent) -> Bool {
        guard let view, let window = view.window, event.window === window else { return false }
        return view.bounds.intersection(view.visibleRect)
            .contains(view.convert(event.locationInWindow, from: nil))
    }
}

struct EditorTextInputRegionAnchor: NSViewRepresentable {
    let region: EditorTextInputRegion

    func makeNSView(context: Context) -> EditorTextInputAnchorView {
        let view = EditorTextInputAnchorView()
        region.view = view
        return view
    }

    func updateNSView(_ view: EditorTextInputAnchorView, context: Context) {
        region.view = view
    }
}

final class EditorTextInputAnchorView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var acceptsFirstResponder: Bool { false }
}

@MainActor
enum EditorTextInputHitTesting {
    static func targetsTextInput(at pointInWindow: NSPoint, in window: NSWindow) -> Bool {
        if let editor = window.firstResponder as? NSTextView, editor.isEditable,
           editor.bounds.intersection(editor.visibleRect)
               .contains(editor.convert(pointInWindow, from: nil)) {
            return true
        }
        guard let content = window.contentView else { return false }
        let point = content.superview?.convert(pointInWindow, from: nil) ?? pointInWindow
        var candidate = content.hitTest(point)
        while let view = candidate {
            if let field = view as? NSTextField, field.isEditable { return true }
            if let editor = view as? NSTextView, editor.isEditable { return true }
            candidate = view.superview
        }
        return false
    }
}
