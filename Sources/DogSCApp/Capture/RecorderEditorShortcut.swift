import AppKit
import SwiftUI

/// Only the two shortcuts observe this, not the canvas or the playback graph.
@MainActor
final class EditorRecorderControl: ObservableObject {
    enum Action {
        case show, hide, focus, review, selecting

        var title: String {
            switch self {
            case .show: appLocalized("显示录制条")
            case .hide: appLocalized("隐藏录制条")
            case .focus: appLocalized("显示录制控件")
            case .review: appLocalized("回看录制")
            case .selecting: appLocalized("正在选择录制范围")
            }
        }
    }

    @Published private(set) var action: Action = .show

    func update(recorder: AppModel, besideEditor: Bool, hidden: Bool) {
        let next: Action
        if !besideEditor || hidden { next = .show }
        else if recorder.phase == .recordingComplete { next = .review }
        else if recorder.phase != .setup || recorder.cameraStudioIsPresented { next = .focus }
        else if recorder.captureSetup.isPresentingSelection { next = .selecting }
        else { next = .hide }
        if action != next { action = next }
    }
}

/// With no project to resume, use the same slot for the project picker.
private struct EditorShortcut: Equatable {
    let project: URL?
    let title: String
    let hidesRecorder: Bool

    @MainActor init(project: URL?, hidesRecorder: Bool) {
        self.project = project
        self.hidesRecorder = hidesRecorder
        title = hidesRecorder ? appLocalized("隐藏录制条") : appLocalized(project == nil ? "打开项目…" : "继续剪辑")
    }

    @MainActor var libraryWidth: CGFloat {
        let text = (appLocalized("项目库") as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)])
        return ceil(text.width) + 46
    }
    @MainActor var panelWidth: CGFloat { libraryWidth + 1 + actionWidth }
    @MainActor var actionWidth: CGFloat {
        let text = (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)])
        return ceil(text.width) + 46
    }
}

private struct RecorderEditorButton: View {
    let shortcut: EditorShortcut
    let resume: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            RecorderNativeActionButton(
                accessibilityLabel: appLocalized("项目库"), accessibilityIdentifier: "recorder.library",
                width: shortcut.libraryWidth, height: 36, cornerRadius: 13,
                action: { ProjectLibraryWindow.shared.show() }
            ) {
                HStack(spacing: 6) {
                    AppLineIcon(kind: .projects, size: 15).foregroundStyle(EditorTheme.focus)
                    Text(appLocalized("项目库")).font(.appUI(size: 12, weight: .medium)).foregroundStyle(EditorTheme.primaryText)
                }
            }
            Divider().frame(width: 1, height: 16)
            action
        }
        .recorderSurface(radius: 13)
    }

    private var action: some View {
        RecorderNativeActionButton(
            accessibilityLabel: shortcut.title, accessibilityIdentifier: "recorder.resume",
            width: shortcut.actionWidth, height: 36, cornerRadius: 13, action: resume
        ) {
            HStack(spacing: 6) {
                AppLineIcon(kind: shortcut.hidesRecorder ? .chevronDown : (shortcut.project == nil ? .folder : .editorLayout), size: 15)
                    .foregroundStyle(EditorTheme.focus)
                Text(shortcut.title).font(.appUI(size: 12, weight: .medium)).lineLimit(1)
                    .foregroundStyle(EditorTheme.primaryText)
            }
        }
        .help(shortcut.project?.deletingPathExtension().lastPathComponent ?? shortcut.title)
    }
}

/// A tightly cropped child panel lets the recorder keep its original drag
/// area and screenshot bounds. Its placement tracks edge drags across displays.
struct RecorderEditorShortcut: NSViewRepresentable {
    static let identifier = NSUserInterfaceItemIdentifier("recorder.editorShortcut")
    @ObservedObject var model: AppModel
    @ObservedObject private var menu = RecorderPopoverPresenter.shared
    @ObservedObject private var control = WindowCoordinator.recorderControl

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {
        guard menu.identifier == nil, model.phase == .setup, !model.captureSetup.isPresentingSelection,
              !model.showsRequiredPermissionGate else {
            view.update(nil, model: model)
            return
        }
        let hides = control.action == .hide
        view.update(EditorShortcut(project: hides ? nil : model.recentProjects.first, hidesRecorder: hides), model: model)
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
        private var label: EditorShortcut?
        private var scheduled = false
        private var displayed: EditorShortcut?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window { detach() }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            (window as? RecorderPanel)?.editorShortcut = self
            for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification,
                         NSWindow.didChangeScreenNotification, NSWindow.didChangeOcclusionStateNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(schedule),
                                                       name: name, object: window)
            }
            schedule()
        }

        func detach() {
            if let owner = window as? RecorderPanel, owner.editorShortcut === self {
                owner.editorShortcut = nil
            }
            NotificationCenter.default.removeObserver(self)
            dismiss()
        }

        fileprivate func update(_ newLabel: EditorShortcut?, model: AppModel) {
            guard newLabel != label || self.model !== model else { return }
            if self.model !== model { displayed = nil }
            self.model = model
            label = newLabel
            schedule()
        }

        @objc func schedule() {
            guard !scheduled, panel != nil || label != nil else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                self?.scheduled = false
                self?.place()
            }
        }

        private func place() {
            guard let label, let owner = window, owner.isVisible, owner.isOnActiveSpace,
                  !owner.ignoresMouseEvents, let screen = owner.screen,
                  let model, model.phase == .setup, !model.captureSetup.isPresentingSelection else {
                dismiss()
                return
            }
            let width = label.panelWidth
            let frame = RecorderEditorShortcut.frame(for: width, owner: owner.frame, visible: screen.visibleFrame)
            let child = panel ?? NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                         backing: .buffered, defer: false)
            if panel == nil {
                child.identifier = RecorderEditorShortcut.identifier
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
                let row = RecorderEditorButton(shortcut: label) { [weak model] in
                    guard let model, model.phase == .setup else { return }
                    if label.hidesRecorder { WindowCoordinator.hideRecorderBesideEditor() }
                    else if let url = label.project { model.requestOpenProject(at: url) }
                    else { model.openProjectPicker() }
                }
                let host = NSHostingView(rootView: row.appControlFocusAppearance())
                host.sizingOptions = []
                child.contentView = host
                displayed = label
            }
            if child.frame != frame { child.setFrame(frame, display: false) }
            if panel == nil || child.parent !== owner || !child.isVisible {
                child.contentView?.layoutSubtreeIfNeeded()
                if child.parent !== owner { owner.addChildWindow(child, ordered: .above) }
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
