import AppKit
import SwiftUI

@MainActor
final class IOSDeviceCaptureSelector {
    var onSelect: ((CaptureDeviceInfo, CaptureSelectionToken) -> Void)?
    var onStart: ((CaptureDeviceInfo, CaptureSelectionToken) -> Void)?
    var onCancel: ((CaptureSelectionToken) -> Void)?
    var onRefresh: (() -> Void)?

    private var panel: IOSDeviceSelectionPanel?
    private var devices: [CaptureDeviceInfo] = []
    private var selectedDeviceID: String?
    private var localKeyMonitor: Any?
    private var recorderMoveObservers: [NSObjectProtocol] = []
    private var activeToken: CaptureSelectionToken?
    private var refreshing = false
    private let transition = WindowDissolve()

    func start(
        devices: [CaptureDeviceInfo],
        on displayID: UInt32? = nil,
        token: CaptureSelectionToken
    ) {
        stop()
        activeToken = token
        self.devices = devices
        selectedDeviceID = nil
        guard let screen = screen(for: displayID) else {
            activeToken = nil
            onCancel?(token)
            return
        }
        let panel = IOSDeviceSelectionPanel(screen: screen)
        panel.onSelect = { [weak self] id in self?.select(id: id, token: token) }
        panel.onStart = { [weak self] in self?.startSelectedDevice(token: token) }
        panel.onRefresh = { [weak self] in self?.refreshDevices(token: token) }
        panel.onCancel = { [weak self] in self?.cancelSelection(token: token) }
        self.panel = panel
        updatePanel()
        installRecorderMoveObservers()
        installKeyMonitor()
        NSApplication.shared.activate(ignoringOtherApps: true)
        transition.run(panel, .enter)
        DispatchQueue.main.async { [weak panel] in
            panel?.makeFirstResponder(nil)
        }
    }

    func stop() {
        removeKeyMonitor()
        removeRecorderMoveObservers()
        transition.cancel()
        panel?.orderOut(nil)
        refreshing = false
        panel = nil
        devices = []
        selectedDeviceID = nil
        activeToken = nil
    }

    func updateDevices(_ devices: [CaptureDeviceInfo]) {
        guard panel != nil, refreshing || devices != self.devices else { return }
        refreshing = false
        self.devices = devices
        if let selectedDeviceID,
           !devices.contains(where: { $0.id == selectedDeviceID }) {
            self.selectedDeviceID = nil
        }
        updatePanel()
    }

    private func select(id: String, token: CaptureSelectionToken) {
        guard activeToken == token, devices.contains(where: { $0.id == id }) else { return }
        selectedDeviceID = id
        updatePanel()
        if let device = devices.first(where: { $0.id == id }) {
            onSelect?(device, token)
        }
    }

    private func refreshDevices(token: CaptureSelectionToken) {
        guard activeToken == token, !refreshing, let onRefresh else { return }
        refreshing = true
        updatePanel()
        onRefresh()
    }

    private func updatePanel() {
        panel?.update(devices: devices, selectedDeviceID: selectedDeviceID, refreshing: refreshing)
    }

    private func step(_ delta: Int) {
        guard !devices.isEmpty, let token = activeToken else { return }
        let origin = devices.firstIndex(where: { $0.id == selectedDeviceID }) ?? (delta > 0 ? -1 : devices.count)
        let index = min(devices.count - 1, max(0, origin + delta))
        if devices[index].id != selectedDeviceID { select(id: devices[index].id, token: token) }
    }

    private func startSelectedDevice(token: CaptureSelectionToken) {
        guard activeToken == token else { return }
        guard let selectedDeviceID,
              let device = devices.first(where: { $0.id == selectedDeviceID }) else { return }
        stop()
        onStart?(device, token)
    }

    private func cancelSelection(token: CaptureSelectionToken) {
        guard activeToken == token else { return }
        stop()
        onCancel?(token)
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
            [weak self] event in
            guard let self, let token = self.activeToken, let panel = self.panel,
                  event.window === panel || (event.window != nil && event.window === RecorderCaptureSourceAnchorResolver.recorderWindow)
            else { return event }
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "r" {
                if !event.isARepeat { self.startSelectedDevice(token: token) }
                return nil
            }
            guard modifiers.isEmpty else { return event }
            switch event.keyCode {
            case 53: self.cancelSelection(token: token)
            case 125, 126: self.step(event.keyCode == 125 ? 1 : -1)
            case 36, 76:
                guard self.selectedDeviceID != nil, !event.isARepeat else { return event }
                self.startSelectedDevice(token: token)
            default: return event
            }
            return nil
        }
    }

    private func removeKeyMonitor() {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
    }

    private func installRecorderMoveObservers() {
        removeRecorderMoveObservers()
        guard let recorderWindow = RecorderCaptureSourceAnchorResolver.recorderWindow else {
            return
        }
        let names: [Notification.Name] = [
            NSWindow.didMoveNotification,
            NSWindow.didResizeNotification,
            NSWindow.didChangeScreenNotification,
        ]
        recorderMoveObservers = names.map { name in
            NotificationCenter.default.addObserver(
                forName: name,
                object: recorderWindow,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.panel?.reposition() }
            }
        }
    }

    private func removeRecorderMoveObservers() {
        recorderMoveObservers.forEach(NotificationCenter.default.removeObserver)
        recorderMoveObservers = []
    }

    private func screen(for displayID: UInt32?) -> NSScreen? {
        if let displayID,
           let selected = NSScreen.screens.first(where: { screen in
               guard let number = screen.deviceDescription[
                   NSDeviceDescriptionKey("NSScreenNumber")
               ] as? NSNumber else { return false }
               return number.uint32Value == displayID
           }) {
            return selected
        }
        return NSScreen.main ?? NSScreen.screens.first
    }
}

/// iOS uses a list, so the native panel occupies only the space of the list.
/// Other apps and the recorder remain reachable while a cable is connected.
private final class IOSDeviceSelectionPanel: NSPanel {
    var onSelect: ((String) -> Void)?
    var onStart: (() -> Void)?
    var onRefresh: (() -> Void)?
    var onCancel: (() -> Void)?
    private var host: NSHostingView<IOSDeviceSelectionCard>?
    private let preferredScreen: NSScreen
    private var count = 0

    init(screen: NSScreen) {
        preferredScreen = screen
        let initial = CaptureSelectionCardPlacement.deviceFrame(count: 0,
            anchor: RecorderCaptureSourceAnchorResolver.recorderFrame, visible: screen.visibleFrame)
        super.init(contentRect: initial, styleMask: .borderless, backing: .buffered, defer: false)
        identifier = NSUserInterfaceItemIdentifier("cn.laogou.dogsc.device-picker")
        title = appLocalized("选择要录制的设备")
        appearance = AppPreferences.appearancePreference.appKitAppearance
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .none
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        level = CaptureWindowLevelPolicy.level(for: .selectionOverlay)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        sharingType = .readOnly
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func reposition() {
        let anchor = RecorderCaptureSourceAnchorResolver.recorderFrame
        let display = RecorderCaptureSourceAnchorResolver.recorderWindow?.screen ?? preferredScreen
        let frame = CaptureSelectionCardPlacement.deviceFrame(count: count, anchor: anchor, visible: display.visibleFrame)
        if frame != self.frame { setFrame(frame, display: true) }
    }

    func update(devices: [CaptureDeviceInfo], selectedDeviceID: String?, refreshing: Bool) {
        count = devices.count
        reposition()
        let card = IOSDeviceSelectionCard(
            devices: devices, selectedDeviceID: selectedDeviceID, refreshing: refreshing,
            onSelect: { [weak self] id in self?.onSelect?(id) },
            onStart: { [weak self] in self?.onStart?() },
            onRefresh: { [weak self] in self?.onRefresh?() },
            onCancel: { [weak self] in self?.onCancel?() }
        )
        if let host {
            host.rootView = card
        } else {
            let view = NSHostingView(rootView: card)
            view.sizingOptions = []
            view.frame = NSRect(origin: .zero, size: frame.size)
            view.autoresizingMask = [.width, .height]
            contentView = view
            host = view
        }
    }
}

private struct IOSDeviceSelectionCard: View {
    let devices: [CaptureDeviceInfo]
    let selectedDeviceID: String?
    let refreshing: Bool
    let onSelect: (String) -> Void
    let onStart: () -> Void
    let onRefresh: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Text("选择要录制的设备")
                    .font(.appUI(size: 14.5, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.88)
                Spacer(minLength: 0)
                if !devices.isEmpty {
                    Button(action: onRefresh) {
                        Group {
                            if refreshing { ActivityRing(tint: EditorTheme.focus).frame(width: 14, height: 14) }
                            else { AppLineIcon(kind: .refresh, size: 15) }
                        }.frame(width: 28, height: 28)
                    }
                    .disabled(refreshing)
                    .buttonStyle(RecorderCirclePressStyle())
                    .help("重新扫描").accessibilityLabel("重新扫描")
                }
                Button(action: onCancel) {
                    AppLineIcon(kind: .close, size: 13).frame(width: 28, height: 28)
                }
                .buttonStyle(RecorderCirclePressStyle())
                .help("按 Esc 取消").accessibilityLabel("取消")
            }
            .padding(.leading, 8)
            .frame(height: 36)
            if devices.isEmpty {
                HStack(spacing: 12) {
                    RecorderGlyph(.phone, 25).foregroundStyle(EditorTheme.focus)
                        .frame(width: 40, height: 40)
                        .background(RecorderStyle.selection, in: RoundedRectangle(cornerRadius: 11))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("未发现可录制设备").font(.appUI(size: 13, weight: .medium))
                        Text("连接数据线，并在设备上完成解锁与信任")
                            .font(.appUI(size: 11.5))
                            .foregroundStyle(RecorderStyle.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(devices) { device in
                                DeviceSelectionRow(device: device, selected: selectedDeviceID == device.id) {
                                    onSelect(device.id)
                                }
                                .id(device.id)
                            }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .onChange(of: selectedDeviceID) { _, id in
                        if let id { withAnimation(RecorderMotion.quick) { proxy.scrollTo(id) } }
                    }
                }
            }
            HStack {
                if !devices.isEmpty {
                    Text("↑ ↓").font(.appUI(size: 12, weight: .medium))
                    Text("选择设备").font(.appUI(size: 11.5))
                }
                Spacer()
                if devices.isEmpty {
                    Button(action: onRefresh) {
                        HStack(spacing: 7) {
                            if refreshing { ActivityRing(tint: RecorderStyle.muted).frame(width: 13, height: 13) }
                            else { AppLineIcon(kind: .refresh, size: 13) }
                            Text("重新扫描")
                        }
                    }
                    .buttonStyle(AppSheetButtonStyle())
                    .disabled(refreshing)
                } else {
                    Button(action: onStart) {
                        HStack(spacing: 8) {
                            EditorSymbol("record.circle", size: 14)
                            Text("开始录制")
                        }
                    }
                    .buttonStyle(AppSheetButtonStyle(kind: .primary))
                    .disabled(selectedDeviceID == nil)
                    .help("⌘R")
                }
            }
            .foregroundStyle(RecorderStyle.muted)
            .padding(.top, 11).padding(.horizontal, 6)
            .frame(height: 50)
        }
        .padding(14)
        .foregroundStyle(RecorderStyle.ink)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RecorderStyle.base)
        .clipShape(RoundedRectangle(cornerRadius: RecorderStyle.cardRadius, style: .continuous))
        .appControlFocusAppearance()
    }
}

private struct DeviceSelectionRow: View {
    let device: CaptureDeviceInfo
    let selected: Bool
    let onSelect: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 10) {
                RecorderGlyph(.phone, 18)
                Text(device.name)
                    .font(.appUI(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 2)
                AppLineIcon(kind: .check, size: 14)
                    .opacity(selected ? 1 : 0)
            }
            .padding(.horizontal, 11)
            .frame(maxWidth: .infinity, minHeight: 42)
            .foregroundStyle(selected ? EditorTheme.focus : RecorderStyle.ink)
            .background(selected ? RecorderStyle.selection : hovering ? RecorderStyle.well : .clear,
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .contentShape(Rectangle())
        }
        .padding(.vertical, 2)
        .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 9, showsHover: false))
        .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .focusEffectDisabled()
        .onHover { hovering = $0 }
        .animation(RecorderMotion.fade, value: hovering)
        .animation(RecorderMotion.quick, value: selected)
        .help(device.name)
        .accessibilityLabel(device.name)
        .accessibilityValue(Text(appLocalized(selected ? "已选择" : "未选择")))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
