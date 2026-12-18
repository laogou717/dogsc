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

/// The lower row stays in place when the source wheel lands on a mode
/// without a framing action. Long window names shrink before the editor key.
private struct RecorderShortcuts: Equatable {
    let target: RecorderFramingLabel?
    let project: URL?

    var title: String { appLocalized(project == nil ? "打开项目…" : "继续剪辑") }
    var editorWidth: CGFloat {
        let text = (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)])
        return ceil(text.width) + 46
    }
    @MainActor var panelWidth: CGFloat {
        guard let target else { return editorWidth }
        return min(358, RecorderFramingLabelView(label: target).panelWidth + 1 + editorWidth)
    }
}

private struct RecorderShortcutRow: View {
    let shortcuts: RecorderShortcuts
    let width: CGFloat
    let choose: (RecorderSourceMode) -> Void
    let resume: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            if let label = shortcuts.target {
                RecorderNativeActionButton(
                    accessibilityLabel: label.selected ? label.action + " · " + label.title : label.action,
                    accessibilityIdentifier: "recorder.frame", width: width - shortcuts.editorWidth - 1,
                    height: 36, cornerRadius: 13, action: { choose(label.mode) }
                ) {
                    RecorderFramingLabelView(label: label)
                }
                Rectangle().fill(EditorTheme.hairline).frame(width: 1, height: 16)
            }
            RecorderNativeActionButton(
                accessibilityLabel: shortcuts.title, accessibilityIdentifier: "recorder.resume",
                width: shortcuts.editorWidth, height: 36, cornerRadius: 13, action: resume
            ) {
                HStack(spacing: 6) {
                    AppLineIcon(kind: shortcuts.project == nil ? .folder : .editorLayout, size: 15)
                        .foregroundStyle(EditorTheme.focus)
                    Text(shortcuts.title).font(.appUI(size: 12, weight: .medium)).lineLimit(1)
                        .foregroundStyle(EditorTheme.primaryText)
                }
            }
            .help(shortcuts.project?.deletingPathExtension().lastPathComponent ?? shortcuts.title)
        }
        .recorderSurface(radius: 13)
    }
}

/// A tightly cropped child panel lets the recorder keep its original drag
/// area and screenshot bounds. Its placement tracks edge drags across displays.
struct RecorderFramingTag: NSViewRepresentable {
    static let identifier = NSUserInterfaceItemIdentifier("recorder.framing")
    @ObservedObject var model: AppModel
    let mode: RecorderSourceMode?
    @ObservedObject private var menu = RecorderPopoverPresenter.shared

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {
        guard menu.identifier == nil, model.phase == .setup, !model.captureSetup.isPresentingSelection,
              !model.showsRequiredPermissionGate else {
            view.update(nil, model: model)
            return
        }
        let target = mode.flatMap { $0.allowsFraming ? RecorderFramingLabel(mode: $0, setup: model.captureSetup) : nil }
        let project = WindowCoordinator.activeEditorModel?.currentSession?.packageURL ?? model.recentProjects.first
        view.update(RecorderShortcuts(target: target, project: project), model: model)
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
        private var label: RecorderShortcuts?
        private var scheduled = false
        private var displayed: RecorderShortcuts?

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

        fileprivate func update(_ newLabel: RecorderShortcuts?, model: AppModel) {
            guard newLabel != label || self.model !== model else { return }
            if self.model !== model { displayed = nil }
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
            let width = label.panelWidth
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
                let row = RecorderShortcutRow(shortcuts: label, width: width) { [weak model] mode in
                    model?.selectCaptureSource(mode, intent: .frame)
                } resume: { [weak model] in
                    guard let model, model.phase == .setup else { return }
                    if let url = label.project { model.requestOpenProject(at: url) }
                    else { model.openProjectPicker() }
                }
                let host = NSHostingView(rootView: row.appControlFocusAppearance())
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
