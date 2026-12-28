import SwiftUI

struct ExportCacheSettings: View {
    @AppStorage(EditorExportPreparation.preferenceKey) private var enabled = true
    @AppStorage(PreparedVideoVault.limitKey) private var limitGB = PreparedVideoVault.defaultGB
    @State private var usage: PreparedVideoVault.Usage?
    @State private var currentPackage: URL?
    @State private var clearing = false
    @State private var failed = false
    @State private var custom: String?
    @FocusState private var editingLimit: Bool
    @State private var refreshID = UUID()
    private let vault: PreparedVideoVault?
    private let editorPackage: @MainActor () -> URL?

    init(vault: PreparedVideoVault? = .application,
         editorPackage: @escaping @MainActor () -> URL? = { WindowCoordinator.activeEditorModel?.currentSession?.packageURL }) {
        self.vault = vault
        self.editorPackage = editorPackage
    }

    private var openPackage: URL? { editorPackage() }

    private func limitTitle(_ value: Int) -> String {
        PreparedVideoVault.normalizedLimit(value) == PreparedVideoVault.defaultGB
            ? appLocalized("自动") : "\(value) GB"
    }

    private func size(_ bytes: UInt64) -> String {
        bytes == 0 ? "0 MB" : ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }

    private var breakdown: String {
        if failed { return appLocalized("暂时无法管理缓存") }
        guard let usage else { return appLocalized("所有项目共用") }
        if currentPackage != nil {
            return String(format: appLocalized("当前项目 %@ · 其他项目 %@"), size(usage.current), size(usage.other))
        }
        return String(format: appLocalized("所有项目共用，已用 %@"), size(usage.total))
    }

    private var limitDetail: String {
        if let custom, !custom.isEmpty, PreparedVideoVault.customLimit(custom) == nil {
            return appLocalized("请输入 1 至 65536 的整数")
        }
        let automatic = PreparedVideoVault.normalizedLimit(limitGB) == PreparedVideoVault.defaultGB
        let label = automatic ? String(format: appLocalized("自动上限 %@"), "\(PreparedVideoVault.automaticCeiling / PreparedVideoBudget.gb) GB")
                              : appLocalized("所有项目共用")
        guard let free = usage?.free else { return label }
        return label + " · " + String(format: appLocalized("磁盘可用 %@"), size(free))
    }

    var body: some View {
        SettingsGroup("导出缓存", icon: .storage) {
            SettingsRow("后台预渲染", detail: "关闭项目后保留，删除项目时清理") {
                EditorToggle(isOn: $enabled)
                    .accessibilityLabel(appLocalized("后台预渲染"))
            }
            SettingsRow("缓存上限", detail: limitDetail) {
                if custom != nil {
                    TextField("GB", text: Binding(get: { custom ?? "" }, set: { custom = $0 }))
                        .textFieldStyle(.plain)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 64)
                        .padding(.horizontal, 9).frame(height: 28)
                        .background(EditorTheme.chrome(0.07), in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control))
                        .focused($editingLimit)
                        .onAppear { editingLimit = true }
                        .onSubmit { applyCustomLimit() }
                        .onExitCommand { custom = nil }
                        .accessibilityLabel(appLocalized("缓存上限（GB）"))
                    Text("GB").foregroundStyle(EditorTheme.secondaryText)
                    Button(appLocalized("取消")) { custom = nil }.buttonStyle(.appSheetGhost)
                    Button(appLocalized("应用")) { applyCustomLimit() }
                        .buttonStyle(.appSheetPrimary)
                        .disabled(PreparedVideoVault.customLimit(custom ?? "") == nil)
                } else {
                    SettingsMenu(limitTitle(limitGB)) {
                        ForEach(PreparedVideoVault.limits, id: \.self) { value in
                            Button(limitTitle(value)) { setLimit(value) }
                        }
                        Divider()
                        Button(appLocalized("自定义…")) {
                            custom = String(limitGB > 0 ? limitGB : Int(PreparedVideoVault.automaticCeiling / PreparedVideoBudget.gb))
                        }
                    }
                    .accessibilityLabel(appLocalized("缓存上限"))
                    .help(appLocalized("仅限制已保存的缓存，不预占磁盘空间。降低上限会优先清理较久未用的缓存。"))
                    .disabled(clearing || (usage == nil && !failed))
                }
            }
            SettingsRow("缓存占用", detail: breakdown, last: true) {
                Button(appLocalized(clearing ? "正在清理" : currentPackage == nil ? "清空缓存" : "清理其他项目")) {
                    // A session could have opened or switched behind Settings.
                    guard currentPackage == openPackage else { reload(); return }
                    clearing = true
                    Task {
                        await refresh(clear: true)
                        clearing = false
                    }
                }
                .accessibilityIdentifier("settings.exportCache.clear")
                .buttonStyle(.appSheetGhost)
                .disabled(clearing || (usage?.other ?? 0) == 0 || custom != nil)
            }
        }
        .onAppear { reload() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            if !clearing, currentPackage != openPackage { reload() }
        }
        .onChange(of: limitGB) { _, _ in reload() }
        .task(id: refreshID) { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .preparedVideoCacheSizeChanged)) { note in
            if !clearing, let total = note.object as? UInt64, total != usage?.total {
                Task { await refresh(readOnly: true) }
            }
        }
    }

    private func applyCustomLimit() {
        guard let value = PreparedVideoVault.customLimit(custom ?? "") else { return }
        setLimit(value)
    }

    private func setLimit(_ value: Int) {
        guard currentPackage == openPackage else { reload(); return }
        let next = PreparedVideoVault.limitBytes(value)
        guard currentPackage != nil, next < PreparedVideoVault.limitBytes(limitGB),
              usage == nil || next < (usage?.current ?? 0) else {
            limitGB = value
            custom = nil
            return
        }
        let package = currentPackage
        let warning = AppDialog(
            title: "调低缓存上限？",
            message: "当前项目的部分缓存可能被清理，下次需要重新渲染。项目和素材会保留。",
            layout: .cacheReduction,
            actions: [
                .init(id: "cancel", title: "取消", role: .cancel),
                .init(id: "reduce", title: "调低上限", role: .destructive)
            ])
        AppDialogPresenter.present(warning) { response in
            guard response.actionID == "reduce", openPackage == package else { return }
            limitGB = value
            custom = nil
        }
    }

    private func reload() {
        currentPackage = openPackage
        usage = nil
        refreshID = UUID()
    }

    private func refresh(clear: Bool = false, readOnly: Bool = false) async {
        let package = currentPackage
        let request = refreshID
        do {
            guard let vault else { throw CocoaError(.fileReadUnknown) }
            guard !clear || package == openPackage else { reload(); return }
            let value = try await Task.detached(priority: .utility) {
                let owner = PreparedVideoOwner(package)
                guard package == nil || owner != nil else { throw CocoaError(.fileNoSuchFile) }
                if clear { try vault.removeAll(except: owner) }
                else if !readOnly { try vault.maintain(preferring: owner) }
                return try vault.usage(for: owner)
            }.value
            if clear {
                NotificationCenter.default.post(name: package == nil ? .clearPreparedVideoCache : .reclaimedPreparedVideoSpace,
                                                object: package)
            }
            guard !Task.isCancelled, request == refreshID, !readOnly || !clearing else { return }
            if openPackage != package { reload(); return }
            usage = value
            failed = false
        } catch {
            if !Task.isCancelled, request == refreshID { failed = true }
        }
    }
}
