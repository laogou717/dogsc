import AppKit
import SwiftUI

/// Positions are in AppKit screen points. Prefer the free space immediately
/// above or below Settings. If both are unavailable, use its navigation column.
struct PermissionStripPlacement: Equatable {
    let frame: CGRect
    let vertical: Bool

    static func beside(_ settings: CGRect, in display: CGRect) -> Self {
        let safe = display.insetBy(dx: 5, dy: 5)
        let visible = settings.intersection(safe)
        let anchor = visible.isNull ? safe : visible
        func fit(_ box: CGRect, in area: CGRect) -> CGRect {
            let size = CGSize(width: min(box.width, area.width), height: min(box.height, area.height))
            return CGRect(x: min(max(box.minX, area.minX), area.maxX - size.width).rounded(),
                          y: min(max(box.minY, area.minY), area.maxY - size.height).rounded(),
                          width: floor(size.width), height: floor(size.height))
        }
        let width = min(safe.width, min(570, max(398, floor(anchor.width * 0.68))))
        let height: CGFloat = 78
        for y in [settings.maxY + 8, settings.minY - height - 8] {
            let rect = CGRect(x: anchor.midX - width / 2, y: y, width: width, height: height)
            if rect.minY >= safe.minY, rect.maxY <= safe.maxY {
                return Self(frame: fit(rect, in: safe), vertical: false)
            }
        }
        let column = min(222, floor(settings.width * 0.31))
        let w = max(154, min(188, column - 21))
        let rect = CGRect(x: settings.minX + (column - w) / 2, y: anchor.midY - 95, width: w, height: 190)
        let area = anchor.width >= w && anchor.height >= 190 ? anchor : safe
        return Self(frame: fit(rect, in: area), vertical: true)
    }
}

/// A password sheet or a trip to Finder can take longer than one poll.
/// Hide immediately when Settings loses focus, without losing the guide.
/// Retire it promptly once Settings closes or the user is back in DogSC.
struct PermissionStripAbsence {
    private var firstMiss: TimeInterval?
    private var lastLimit: TimeInterval?

    mutating func expired(at now: TimeInterval, wasVisible: Bool, returned: Bool) -> Bool {
        let limit: TimeInterval = wasVisible ? (returned ? 1.2 : 60) : 12
        if limit != lastLimit {
            firstMiss = now
            lastLimit = limit
        }
        return now - (firstMiss ?? now) >= limit
    }
}

@MainActor
final class PermissionStripModel: ObservableObject {
    enum Phase { case idle, dragging, retry, waiting }
    @Published var phase = Phase.idle
    @Published var vertical = false
    @Published var ready = false
    @Published var other: RequiredRecordingPermissionKind?
    let permission: RequiredRecordingPermissionKind
    let url: URL
    var held = false
    var onAccepted: (() -> Void)?
    var onReturn: (() -> Void)?
    var onNext: ((RequiredRecordingPermissionKind) -> Void)?

    init(_ permission: RequiredRecordingPermissionKind, url: URL) {
        self.permission = permission
        self.url = url.standardizedFileURL
    }

    func end(accepted: Bool) {
        held = false
        phase = accepted ? .waiting : .retry
        if accepted { onAccepted?() }
    }

    func reveal() { NSWorkspace.shared.activateFileViewerSelecting([url]) }
}

struct DraggableApplicationIcon: NSViewRepresentable {
    let strip: PermissionStripModel

    func makeNSView(context: Context) -> ApplicationBundleDragView {
        ApplicationBundleDragView(strip: strip)
    }

    func updateNSView(_ view: ApplicationBundleDragView, context: Context) {
        view.refreshLanguage()
    }
}

@MainActor
final class ApplicationBundleDragView: NSView, NSDraggingSource {
    private let strip: PermissionStripModel
    private var start: NSPoint?
    private weak var activeSession: NSDraggingSession?
    private var releaseCheck: Task<Void, Never>?
    private let icon: NSImage

    init(strip: PermissionStripModel) {
        self.strip = strip
        icon = NSWorkspace.shared.icon(forFile: strip.url.path)
        super.init(frame: .zero)
        setAccessibilityRole(.button)
        refreshLanguage()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    func refreshLanguage() {
        setAccessibilityLabel(String(format: appLocalized("可拖动的 %@ 应用图标"), AppIdentity.displayName))
        setAccessibilityHelp(appLocalized("拖到系统设置的应用列表，或按下以在 Finder 中显示"))
    }
    override func accessibilityPerformPress() -> Bool { strip.reveal(); return true }
    override func draw(_ dirtyRect: NSRect) {
        icon.draw(in: bounds, from: .zero, operation: .sourceOver,
                  fraction: strip.phase == .dragging ? 0.48 : 1, respectFlipped: true,
                  hints: [.interpolation: NSImageInterpolation.high])
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .openHand)
    }

    // The icon is only the drag image. Hand other applications the actual
    // signed bundle's file URL, without offering a bitmap or a web URL.
    static func fileItem(at url: URL) -> NSPasteboardItem {
        let file = NSPasteboardItem()
        file.setString(url.standardizedFileURL.absoluteString, forType: .fileURL)
        return file
    }

    override func mouseDown(with event: NSEvent) {
        strip.held = true
        start = event.locationInWindow
    }
    override func mouseUp(with event: NSEvent) {
        if start != nil {
            strip.held = false
            start = nil
            strip.reveal()
        }
    }
    override func mouseDragged(with event: NSEvent) {
        let p = event.locationInWindow
        guard let start, hypot(p.x - start.x, p.y - start.y) >= 3 else { return }
        self.start = nil
        strip.phase = .dragging
        needsDisplay = true
        let item = NSDraggingItem(pasteboardWriter: Self.fileItem(at: strip.url))
        item.setDraggingFrame(bounds, contents: icon)
        // A disappearing destination may never call endedAt. In that case
        // stop suppressing panel placement once the mouse has been released.
        releaseCheck?.cancel()
        releaseCheck = Task { @MainActor [weak self] in
            var released: TimeInterval?
            while !Task.isCancelled, self?.strip.held == true {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                if NSEvent.pressedMouseButtons & 1 != 0 { released = nil; continue }
                let now = ProcessInfo.processInfo.systemUptime
                if let released {
                    if now - released > 0.55 { self?.end(accepted: false); return }
                } else { released = now }
            }
        }
        let session = beginDraggingSession(with: [item], event: event, source: self)
        activeSession = session
        session.animatesToStartingPositionsOnCancelOrFail = true
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }
    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }
    func draggingSession(_ session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) {
        guard strip.held, activeSession == nil || activeSession === session else { return }
        end(accepted: !operation.isEmpty)
    }
    private func end(accepted: Bool) {
        releaseCheck?.cancel()
        releaseCheck = nil
        activeSession = nil
        strip.end(accepted: accepted)
        needsDisplay = true
    }
}

final class PermissionStripHost: NSHostingView<PermissionDragAssistantView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct PermissionDragAssistantView: View {
    @ObservedObject var strip: PermissionStripModel
    private var name: String { strip.url.deletingPathExtension().lastPathComponent }
    private var permission: RequiredRecordingPermissionKind { strip.permission }
    private var message: String {
        switch strip.phase {
        case .idle:
            return appLocalized(permission == .screenRecording ? "将图标拖入第一个录屏列表" : "将图标拖入辅助功能列表")
        case .dragging: return appLocalized("在应用列表内松手")
        case .waiting: return appLocalized("请确认并打开应用开关")
        case .retry: return appLocalized("也可点列表下方的「＋」")
        }
    }
    private var caption: String {
        switch strip.phase {
        case .waiting: return appLocalized("系统可能要求重新打开应用")
        case .retry: return String(format: appLocalized("选择 %@"), strip.url.lastPathComponent)
        default: return appLocalized("已有此项，直接打开开关")
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let layout = strip.vertical ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Group {
                if strip.ready {
                    AppLineIcon(kind: .checkCircle, size: 30).foregroundStyle(EditorTheme.focus)
                } else {
                    DraggableApplicationIcon(strip: strip).accessibilityIdentifier("permission.drag")
                }
            }
            .frame(width: 52, height: 52)
            VStack(alignment: strip.vertical ? .center : .leading, spacing: 3) {
                if strip.ready {
                    Text(String(format: appLocalized("已允许%@"), permission.title))
                        .font(.appUI(size: 13.5, weight: .semibold))
                    Button {
                        if let next = strip.other { strip.onNext?(next) }
                        else { strip.onReturn?() }
                    } label: {
                        HStack(spacing: 5) {
                            Text(strip.other.map { String(format: appLocalized("设置%@"), $0.title) } ?? appLocalized("返回 DogSC"))
                            AppLineIcon(kind: .arrowRight, size: 13)
                        }
                        .foregroundStyle(EditorTheme.focus).font(.appUI(size: 12, weight: .medium))
                    }.buttonStyle(.editorToolbarPress)
                } else {
                    let heading = strip.vertical ? AnyLayout(VStackLayout(spacing: 1)) : AnyLayout(HStackLayout(spacing: 5))
                    heading {
                        Text(name).font(.appUI(size: 13, weight: .semibold))
                        Text(permission.title).font(.appUI(size: 11.5, weight: .medium))
                            .foregroundStyle(EditorTheme.focus)
                    }
                    Text(message).font(.appUI(size: 12, weight: .medium))
                    Text(caption).font(.appUI(size: 11)).foregroundStyle(EditorTheme.secondaryText)
                }
            }
            .lineLimit(1).minimumScaleFactor(0.8)
            .contentTransition(.opacity)
            if !strip.vertical { Spacer(minLength: 1) }
            if !strip.ready { shortcuts }
            if !strip.vertical { close }
        }
        .padding(.horizontal, strip.vertical ? 7 : 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) { if strip.vertical { close.padding(6) } }
        .foregroundStyle(EditorTheme.primaryText)
        .background(EditorTheme.panelRaised, in: shape)
        .clipShape(shape)
        .animation(SpringMotion.fade, value: strip.ready)
        .appControlFocusAppearance()
    }

    // Opening the next pane is always independent from granting access. A
    // restart may be needed before the first switch reads back as enabled.
    private var shortcuts: some View {
        let layout = strip.vertical ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(spacing: 2))
        return layout {
            if let other = strip.other {
                let forward = permission == .screenRecording
                let action = String(format: appLocalized("打开%@设置"), other.title)
                Button { strip.onNext?(other) } label: {
                    HStack(spacing: 2) {
                        if !forward { AppLineIcon(kind: .chevronLeft, size: 10) }
                        Text(appLocalized(forward ? "下一项" : "上一项"))
                        if forward { AppLineIcon(kind: .chevron, size: 10) }
                    }
                    .frame(minWidth: 52, minHeight: 23).contentShape(Rectangle())
                    .foregroundStyle(EditorTheme.secondaryText)
                }
                .help(action).accessibilityLabel(action)
            }
            Button(action: strip.reveal) {
                Text(appLocalized("定位 App"))
                    .frame(minWidth: 52, minHeight: 23).contentShape(Rectangle())
                    .foregroundStyle(EditorTheme.focus)
            }
            .accessibilityLabel(appLocalized("在 Finder 显示"))
            .help(appLocalized("在 Finder 显示") + " · " + strip.url.path)
        }
        .buttonStyle(.editorToolbarPress)
        .disabled(strip.phase == .dragging)
        .font(.appUI(size: 11.5, weight: .medium))
        .fixedSize()
    }

    private var close: some View {
        Button { strip.onReturn?() } label: {
            AppLineIcon(kind: .close, size: 12).frame(width: 24, height: 24).contentShape(Rectangle())
        }.buttonStyle(.editorToolbarPress).accessibilityLabel(appLocalized("返回 DogSC"))
    }
}
