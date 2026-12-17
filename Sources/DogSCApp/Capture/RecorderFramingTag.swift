import AppKit
import RecorderCore
import SwiftUI

/// Only the description of the target lives here. A preview of a real
/// application would require reading its contents before the user presses Record.
struct RecorderFramingLabel: Equatable {
    let mode: RecorderSourceMode
    let title: String
    let selected: Bool
    let action: String

    @MainActor
    init(mode: RecorderSourceMode, setup: CaptureSetupController) {
        self.mode = mode
        let target = setup.framedTarget(for: mode)
        selected = target != nil
        switch target {
        case let .window(_, name, _, _):
            title = name
        case let .area(id, displayName, rect):
            if let screen = setup.availableDisplays.first(where: { $0.id == id }),
               let pixels = CaptureRegionGrid(
                   bounds: CGRect(x: 0, y: 0, width: screen.width, height: screen.height), scale: 1
               ).sourceRect(rect) {
                title = "\(Int(pixels.width)) × \(Int(pixels.height))"
            } else {
                title = displayName ?? appLocalized("区域")
            }
        default:
            title = appLocalized(mode == .window ? "选择窗口" : "框选区域")
        }
        action = selected ? appLocalized("重选") : title
    }
}

struct RecorderFramingLabelView: View {
    let label: RecorderFramingLabel

    // Match the monospaced numerals in the SwiftUI row. Each side of the
    // optional spacer contributes its own gap, even when it is zero wide.
    var panelWidth: CGFloat {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        func width(_ text: String) -> CGFloat {
            ceil((text as NSString).size(withAttributes: [.font: font]).width)
        }
        let fixed = CGFloat(2 * 12 + 16 + 11) + (label.selected ? 4 : 2) * 8
        let text = width(label.title) + (label.selected ? width(label.action) : 0)
        return min(296, fixed + text + 6)
    }

    var body: some View {
        HStack(spacing: 8) {
            RecorderModeGlyph(mode: label.mode.captureSource, size: 16)
            Text(label.title).foregroundStyle(EditorTheme.primaryText).truncationMode(.middle)
            if label.selected {
                Spacer(minLength: 0)
                Text(label.action).fixedSize()
            }
            AppLineIcon(kind: .external, size: 11)
        }
        .lineLimit(1)
        .font(.appUI(size: 12, weight: .medium))
        .monospacedDigit()
        .foregroundStyle(EditorTheme.accent)
        .padding(.horizontal, 12)
        .contentShape(Rectangle())
    }
}

private struct RecorderFramingButton: View {
    let label: RecorderFramingLabel
    let width: CGFloat
    let choose: () -> Void

    var body: some View {
        RecorderNativeActionButton(
            accessibilityLabel: label.selected ? label.action + " · " + label.title : label.action,
            accessibilityIdentifier: "recorder.frame", width: width, height: 36,
            cornerRadius: 13, action: choose
        ) {
            RecorderFramingLabelView(label: label)
                .contentTransition(.interpolate)
                .animation(RecorderMotion.quick, value: label)
        }
        .recorderSurface(radius: 13)
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
    }
}

/// A tightly cropped child panel lets the recorder keep its original drag
/// area and screenshot bounds. Its placement tracks edge drags across displays.
struct RecorderFramingTag: NSViewRepresentable {
    static let identifier = NSUserInterfaceItemIdentifier("recorder.framing")
    @ObservedObject var model: AppModel
    let mode: RecorderSourceMode
    @ObservedObject private var menu = RecorderPopoverPresenter.shared

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {
        let show = mode.allowsFraming && menu.identifier == nil
            && model.phase == .setup && !model.captureSetup.isPresentingSelection
        view.update(show ? RecorderFramingLabel(mode: mode, setup: model.captureSetup) : nil, model: model)
    }

    static func frame(for width: CGFloat, owner: NSRect, visible: NSRect) -> NSRect {
        let available = visible.insetBy(dx: 8, dy: 8)
        let left = min(max(owner.midX - width / 2, available.minX), available.maxX - width)
        let below = owner.minY - 10 - 36
        let bottom = below >= available.minY ? below : min(available.maxY - 36, owner.maxY + 10)
        return NSRect(x: left.rounded(), y: bottom.rounded(), width: width, height: 36)
    }

    static func dismantleNSView(_ view: Anchor, coordinator: ()) { view.detach() }

    final class Anchor: NSView {
        private weak var model: AppModel?
        private var panel: NSPanel?
        private var label: RecorderFramingLabel?
        private var scheduled = false
        private var displayed: RecorderFramingLabel?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window { detach() }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification,
                         NSWindow.didChangeScreenNotification, NSWindow.didChangeOcclusionStateNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(schedule),
                                                       name: name, object: window)
            }
            schedule()
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            dismiss()
        }

        func update(_ newLabel: RecorderFramingLabel?, model: AppModel) {
            guard newLabel != label || self.model !== model else { return }
            self.model = model
            label = newLabel
            schedule()
        }

        @objc private func schedule() {
            guard !scheduled, panel != nil || label != nil else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                self?.scheduled = false
                self?.place()
            }
        }

        private func place() {
            guard let label, let owner = window, owner.isVisible, let screen = owner.screen,
                  let model, model.phase == .setup, !model.captureSetup.isPresentingSelection else {
                dismiss()
                return
            }
            let width = RecorderFramingLabelView(label: label).panelWidth
            let frame = RecorderFramingTag.frame(for: width, owner: owner.frame, visible: screen.visibleFrame)
            let child = panel ?? NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                         backing: .buffered, defer: false)
            if panel == nil {
                child.identifier = RecorderFramingTag.identifier
                child.isReleasedWhenClosed = false
                child.isOpaque = false
                child.backgroundColor = .clear
                child.hasShadow = true
                child.hidesOnDeactivate = false
                child.animationBehavior = .none
                child.level = owner.level
                child.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            }
            let changed = displayed != label || frame != child.frame
            if displayed != label {
                let host = NSHostingView(rootView: RecorderFramingButton(label: label, width: width) { [weak model] in
                    model?.selectCaptureSource(label.mode, intent: .frame)
                }.appControlFocusAppearance())
                host.sizingOptions = []
                child.contentView = host
                displayed = label
            }
            if child.frame != frame { child.setFrame(frame, display: false) }
            if panel == nil {
                child.contentView?.layoutSubtreeIfNeeded()
                owner.addChildWindow(child, ordered: .above)
                animateRecorderOverlayIn(child)
                child.orderFrontRegardless()
                panel = child
            }
            if changed { FirstUseTourController.controller(for: .recorder).requestUpdate() }
        }

        private func dismiss() {
            guard let child = panel else { return }
            child.parent?.removeChildWindow(child)
            child.orderOut(nil)
            child.close()
            panel = nil
            displayed = nil
            FirstUseTourController.controller(for: .recorder).requestUpdate()
        }
    }
}
