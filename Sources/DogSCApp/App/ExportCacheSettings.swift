import SwiftUI

struct ExportCacheSettings: View {
    @AppStorage(EditorExportPreparation.preferenceKey) private var enabled = true
    @AppStorage(PreparedVideoVault.limitKey) private var limitGB = PreparedVideoVault.defaultGB
    @State private var bytes: UInt64?
    @State private var clearing = false
    @State private var failed = false
    private let vault: PreparedVideoVault?

    init(vault: PreparedVideoVault? = .application) { self.vault = vault }

    private func limitTitle(_ value: Int) -> String {
        PreparedVideoVault.normalizedLimit(value) == PreparedVideoVault.defaultGB
            ? appLocalized("自动") : "\(value) GB"
    }

    private var usage: String {
        if failed { return appLocalized("暂时无法管理缓存") }
        guard let bytes else { return appLocalized("所有项目共用") }
        let size = bytes == 0 ? "0 MB" : ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        return String(format: appLocalized("所有项目共用，已用 %@"), size)
    }

    var body: some View {
        SettingsGroup("导出缓存", icon: .storage) {
            SettingsRow("后台预渲染", detail: "关闭项目后保留，删除项目时清理") {
                EditorToggle(isOn: $enabled)
                    .accessibilityLabel(appLocalized("后台预渲染"))
            }
            SettingsRow("缓存上限", detail: usage, last: true) {
                Button(appLocalized(clearing ? "正在清理" : "清空缓存")) {
                    clearing = true
                    NotificationCenter.default.post(name: .clearPreparedVideoCache, object: nil)
                    Task {
                        await refresh(clear: true)
                        clearing = false
                    }
                }
                .accessibilityIdentifier("settings.exportCache.clear")
                .buttonStyle(.appSheetGhost)
                .disabled(clearing || bytes == 0)
                SettingsMenu(limitTitle(limitGB)) {
                    ForEach(PreparedVideoVault.limits, id: \.self) { value in
                        Button(limitTitle(value)) { limitGB = value }
                    }
                }
                .accessibilityLabel(appLocalized("缓存上限"))
                .help(String(format: appLocalized("自动模式下，所有项目按需共用最多 %@ 的缓存。空间紧张时优先清理较久未用的缓存，为导出留出空间。"),
                             "\(PreparedVideoVault.automaticCeiling / PreparedVideoBudget.gb) GB"))
                .disabled(clearing)
            }
        }
        .task(id: limitGB) { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .preparedVideoCacheSizeChanged)) { note in
            if !clearing, let total = note.object as? UInt64 { bytes = total }
        }
    }

    private func refresh(clear: Bool = false) async {
        do {
            guard let vault else { throw CocoaError(.fileReadUnknown) }
            let value = try await Task.detached(priority: .utility) {
                if clear { try vault.removeAll() }
                return try vault.maintain()
            }.value
            guard !Task.isCancelled else { return }
            bytes = value
            failed = clear && value > 0
        } catch {
            failed = true
        }
    }
}
