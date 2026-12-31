import AppKit

final class EscapeDismissibleWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) {
        guard attachedSheet == nil else {
            super.cancelOperation(sender)
            return
        }
        performClose(sender)
    }
}
