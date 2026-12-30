import SwiftUI
import RecorderCore

struct NewProjectSheet: View {
    let folder: UUID?
    let onCreate: (URL) -> Void
    @State private var title = ""
    @State private var ratio = CanvasAspectRatio.adaptive
    @State private var frameRate = OutputFrameRate.fps60
    @State private var error: String?
    @State private var working = false
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 19) {
            Text(appLocalized("新建项目")).font(.appUI(size: 19, weight: .semibold))
            TextField(appLocalized("未命名项目"), text: $title).textFieldStyle(.plain).padding(11)
                .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 9)).focused($focused)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 14) {
                GridRow {
                    Text(appLocalized("画面比例"))
                    AppSegmentedChoice(options: [.adaptive, .landscape, .portrait, .square, .standard],
                                       selection: $ratio, label: { $0.rawValue }, fillsWidth: true, compact: true)
                }
                GridRow {
                    Text(appLocalized("帧率"))
                    AppSegmentedChoice(options: OutputFrameRate.exportProductChoices, selection: $frameRate,
                                       label: { $0.label }, fillsWidth: true, compact: true)
                }
            }
            LibraryLabel(ProjectStore.savedProjectsFolder.path, .folder)
                .lineLimit(1).truncationMode(.middle).foregroundStyle(EditorTheme.secondaryText)
            if let error { Text(error).foregroundStyle(EditorTheme.destructiveText) }
            Divider()
            HStack(spacing: 17) {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button(appLocalized("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action: create) { Text(appLocalized("创建")).libraryPrimary() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 455).buttonStyle(.plain).disabled(working)
        .foregroundStyle(EditorTheme.primaryText).background(EditorTheme.panelRaised)
        .interactiveDismissDisabled(working).onAppear { focused = true }
    }

    private func create() {
        guard !working, ProjectLibraryWindow.shared.available else { return }
        working = true
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? appLocalized("未命名项目") : trimmed
        Task {
            do {
                let url = try await Task.detached(priority: .userInitiated) { [ratio, frameRate] in
                    try ProjectCreation.empty(title: name, ratio: ratio, frameRate: frameRate, in: ProjectStore.savedProjectsFolder)
                }.value
                ProjectLibraryIndex.shared.assign(url, to: folder)
                onCreate(url)
                dismiss()
            } catch { self.error = appErrorDescription(error); working = false }
        }
    }
}

struct EditFolderSheet: View {
    @State var folder: ProjectFolder
    let sample: LibraryProject?
    @Environment(\.dismiss) private var dismiss
    @State private var photo: NSImage?
    @State private var tab = 0
    @State private var query = ""
    @State private var group = "全部"
    @State private var error: String?
    @FocusState private var focused: Bool

    private var stickers: [FolderMotif] {
        FolderMotif.all.filter { motif in
            (group == "全部" || group == motif.group) && (query.isEmpty ||
                ([motif.id, motif.name] + motif.terms).joined(separator: " ").localizedCaseInsensitiveContains(query))
        }
    }
    private var hasPhoto: Bool { photo != nil || folder.photograph != nil }
    private var isNew: Bool { !ProjectLibraryIndex.shared.folders.contains { $0.id == folder.id } }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text(appLocalized(isNew ? "新建文件夹" : "编辑文件夹")).font(.appUI(size: 18, weight: .semibold))
                Spacer()
                Button { dismiss() } label: { AppLineIcon(kind: .close, size: 17).padding(5).background(EditorTheme.controlWell, in: Circle()) }
                    .accessibilityLabel(appLocalized("关闭"))
            }
            HStack(alignment: .top, spacing: 28) {
                preview.frame(width: 255)
                library.frame(width: 380)
            }
            if let error { Text(error).foregroundStyle(EditorTheme.destructiveText) }
            Divider()
            HStack(spacing: 18) {
                Button {
                    folder = ProjectFolder(id: folder.id, name: folder.name)
                    tab = 0; photo = nil; error = nil
                } label: { LibraryLabel(appLocalized("恢复默认"), .replay) }
                Spacer()
                Button(appLocalized("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action: save) { Text(appLocalized("完成")).libraryPrimary() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(folder.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(24).font(.appUI(size: 13, weight: .medium)).buttonStyle(.plain)
            .foregroundStyle(EditorTheme.primaryText).background(EditorTheme.panelRaised)
            .onAppear { tab = hasPhoto ? (folder.fillsCover ? 2 : 1) : 0; focused = isNew }
    }

    private var preview: some View {
        VStack(spacing: 15) {
            ProjectFolderIcon(folder: folder, width: 201, raised: true, project: sample, draft: photo)
                .frame(maxWidth: .infinity).frame(height: 212)
                .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 14))
            TextField(appLocalized("文件夹名称"), text: $folder.name).textFieldStyle(.plain)
                .font(.appUI(size: 15, weight: .semibold)).focused($focused)
            Divider()
            HStack(spacing: 12) {
                ForEach(FolderPalette.all.indices, id: \.self) { i in
                    Button { folder.tint = i } label: {
                        Circle().fill(FolderPalette.all[i].main).frame(width: 20, height: 20)
                            .overlay { if folder.tint == i { AppLineIcon(kind: .check, size: 17).foregroundStyle(.white) } }
                            .overlay { if folder.tint == i { Circle().stroke(EditorTheme.focus).padding(-2) } }
                    }.accessibilityLabel(appLocalized(["藤紫","湖蓝","杏黄","薄荷","珊瑚","雾灰","新叶","橘子"][i]))
                }
            }
            HStack {
                Toggle(appLocalized("白边"), isOn: $folder.whiteEdge).toggleStyle(.switch).controlSize(.small)
                Spacer()
                FolderBadgePicker(selection: $folder.badge)
            }.disabled(folder.fillsCover)
        }
    }

    private var library: some View {
        VStack(spacing: 13) {
            AppSegmentedChoice(options: [0, 1, 2], selection: $tab,
                               label: { ["图标贴纸", "我的图片", "整面封面"][$0] }, fillsWidth: true)
            .onChange(of: tab) { _, new in
                if hasPhoto { folder.fillsCover = new == 2 }
            }
            if tab == 0 {
                HStack {
                    AppLineIcon(kind: .search, size: 17)
                    TextField(appLocalized("搜索图标"), text: $query).textFieldStyle(.plain)
                }.padding(8).background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 8))
                HStack(spacing: 15) {
                    ForEach(["全部","数码","创作","日常","出行","灵感"], id: \.self) { key in
                        Button(appLocalized(key)) { group = key }.foregroundStyle(group == key ? EditorTheme.focus : EditorTheme.secondaryText)
                    }
                    Spacer()
                }
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 5) {
                        ForEach(stickers) { motif in
                            Button {
                                folder.sticker = motif.id; folder.photograph = nil; photo = nil; folder.fillsCover = false
                            } label: {
                                Image(nsImage: FolderArtwork.subject(motif.id)).resizable().scaledToFit().frame(width: 37, height: 37)
                                    .frame(width: 50, height: 46).contentShape(Rectangle())
                                    .background(!hasPhoto && folder.sticker == motif.id ? EditorTheme.selectionWash : .clear,
                                                in: RoundedRectangle(cornerRadius: 8))
                                    .overlay { if !hasPhoto && folder.sticker == motif.id { RoundedRectangle(cornerRadius: 8).strokeBorder(EditorTheme.focus, lineWidth: 1.5) } }
                            }.help(motif.name).accessibilityLabel(motif.name)
                        }
                    }.padding(.vertical, 2)
                }.frame(height: 204)
            } else {
                Button(action: choose) {
                    VStack(spacing: 15) {
                        AppLineIcon(kind: .photoAdd, size: 38)
                        Text(appLocalized(tab == 2 ? "用图片铺满文件夹封面" : "用自己的图片作为图标"))
                    }.frame(maxWidth: .infinity).frame(height: 281)
                        .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 14))
                }
            }
            HStack {
                Button(action: choose) { LibraryLabel(appLocalized("选取图片"), .image) }
                Spacer()
                Button(appLocalized("粘贴图片")) { use(NSImage(pasteboard: .general)) }
            }.foregroundStyle(EditorTheme.bodyText)
        }
    }

    private func choose() {
        Task {
            if let url = await AppFilePanel.open(configure: { $0.allowedContentTypes = [.image] })?.first {
                use(NSImage(contentsOf: url))
            }
        }
    }
    private func use(_ image: NSImage?) {
        guard let image, image.isValid else { error = appLocalized("无法读取图片"); return }
        photo = image
        if tab == 0 { tab = 1 }
        folder.fillsCover = tab == 2
        error = nil
    }
    private func save() {
        folder.name = folder.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !folder.name.isEmpty else { return }
        do {
            if let photo { folder.photograph = try FolderArtwork.store(photo) }
            ProjectLibraryIndex.shared.save(folder)
            dismiss()
        } catch { self.error = appErrorDescription(error) }
    }
}

/// A native Menu sizes SVG menu items using their intrinsic image dimensions.
/// Keep the artwork and the hit areas independent in both states of the picker.
struct FolderBadgePicker: View {
    @Binding var selection: String
    @State private var open = false

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 5) {
                FolderBadgeSymbol(name: selection, size: 18)
                Text(appLocalized("角标")).font(.appUI(size: 12, weight: .medium))
                AppLineIcon(kind: .chevronDown, size: 12)
                    .foregroundStyle(EditorTheme.secondaryText)
            }
            .padding(.horizontal, 8).frame(height: 28)
            .background(open ? EditorTheme.selectionWash : EditorTheme.controlWell,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(appLocalized("角标"))
        .accessibilityValue(FolderBadgeSymbol.title(selection))
        .popover(isPresented: $open, arrowEdge: .bottom) {
            FolderBadgeGrid(selection: $selection) { open = false }
        }
    }
}

private struct FolderBadgeSymbol: View {
    let name: String
    let size: CGFloat

    static func title(_ name: String) -> String {
        switch name {
        case "film": appLocalized("播放")
        case "pico": appLocalized("星光")
        case "tiny": appLocalized("爱心")
        case "spark": appLocalized("四角星")
        case "sun": appLocalized("笑脸")
        case "bolt": appLocalized("闪电")
        case "sound": appLocalized("音符")
        default: appLocalized("无角标")
        }
    }

    var body: some View {
        Group {
            if name == "off" || !FolderArtwork.badges.contains(name) {
                AppLineIcon(kind: .noSymbol, size: size * 0.85)
                    .foregroundStyle(EditorTheme.secondaryText)
            } else {
                Image(nsImage: FolderArtwork.resource("Marks/badge-\(name).svg")).resizable().scaledToFit()
                    .shadow(color: EditorTheme.contactShadow, radius: 0.8, y: 0.5)
            }
        }.frame(width: size, height: size)
    }
}

struct FolderBadgeGrid: View {
    @Binding var selection: String
    let close: () -> Void
    @State private var hovered: String?

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(32), spacing: 4), count: 4), spacing: 4) {
            ForEach(FolderArtwork.badges, id: \.self) { badge in
                let selected = selection == badge
                let title = FolderBadgeSymbol.title(badge)
                let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
                Button {
                    selection = badge
                    close()
                } label: {
                    FolderBadgeSymbol(name: badge, size: 21)
                        .frame(width: 32, height: 32)
                        .background(selected ? EditorTheme.selectionWash : hovered == badge ? EditorTheme.controlWell : .clear, in: shape)
                        .overlay { if selected { shape.strokeBorder(EditorTheme.focus, lineWidth: 1.25) } }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside { hovered = badge } else if hovered == badge { hovered = nil }
                }
                .help(title).accessibilityLabel(title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }.fixedSize().padding(8)
    }
}
