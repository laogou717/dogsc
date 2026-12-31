import RecorderCore
import SwiftUI

extension RecorderProject {
    mutating func reconcileMediaFolders(previous: RecorderProject, fromAgent: Bool) {
        if !timeline.mediaFolders.folders.isEmpty {
            timeline.mediaFolders.retain(Set(timeline.mediaAssets.map(\.id) + sources.map(\.id)))
        }
        guard fromAgent else { return }
        let old = Set(previous.timeline.mediaAssets.map(\.id))
        let added = timeline.mediaAssets.filter { !old.contains($0.id) && timeline.mediaFolders.location(of: $0.id) == nil }
        for kind in MediaAssetKind.allCases {
            let ids = Set(added.filter { $0.kind == kind }.map(\.id))
            guard !ids.isEmpty else { continue }
            let title = switch kind {
            case .animation: "AI 动效"
            case .audio: "AI 音频"
            case .image: "AI 图片"
            case .video: "AI 视频"
            }
            timeline.mediaFolders.create(appLocalized(title), items: ids, generatedKind: kind)
        }
    }
}

/// Root categories and searches look through folders, so "Video" still finds
/// every video. Inside a folder the same controls narrow just that folder.
struct MediaFolderView {
    let index: MediaFolderIndex
    let current: MediaFolderIndex.Folder?
    let filter: String
    let query: String

    var visibleFolders: [MediaFolderIndex.Folder] {
        guard current == nil, filter.isEmpty else { return [] }
        return query.isEmpty ? index.folders : index.folders.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    func includes(_ id: UUID) -> Bool {
        if let current { return index.location(of: id) == current.id }
        return !query.isEmpty || !filter.isEmpty || index.location(of: id) == nil
    }
}

struct MediaFolderTile: View {
    let folder: MediaFolderIndex.Folder
    let count: Int
    let acceptsFiles: Bool
    @Binding var editingFolderID: UUID?
    let finishRename: (String?) -> Void
    let open: () -> Void
    let drop: ([NSItemProvider]) -> Bool
    @State private var highlighted = false
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if editingFolderID == folder.id {
                HStack(spacing: 8) {
                    AppLineIcon(kind: .folder, size: 20).foregroundStyle(EditorTheme.accent)
                    FolderNameField(folder: folder, finish: finishRename)
                }
                .padding(.horizontal, 10)
                .frame(height: 38)
                .background(RoundedRectangle(cornerRadius: 9).fill(EditorTheme.controlWell))
            } else {
                button
            }
        }
    }

    private var button: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                AppLineIcon(kind: .folder, size: 21)
                    .overlay(alignment: .topTrailing) {
                        if folder.generatedKind != nil {
                            AppLineIcon(kind: .sparkle, size: 10)
                                .background(EditorTheme.panelRaised, in: Circle()).offset(x: 1, y: -1)
                        }
                    }
                    .foregroundStyle(EditorTheme.accent)
                    .scaleEffect(!reduceMotion && highlighted ? 1.12 : 1)
                Text(folder.name)
                    .foregroundStyle(EditorTheme.primaryText)
                    .font(.appUI(size: 12, weight: .medium))
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("\(count)")
                    .font(.appUI(size: 11)).monospacedDigit()
                    .foregroundStyle(EditorTheme.secondaryText)
                    .fixedSize()
            }
            .padding(.horizontal, 10)
            .frame(height: 38)
            .background {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(highlighted ? EditorTheme.selectionWash : hovered ? RecordingDesign.fill2 : EditorTheme.controlWell)
                    .overlay {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(EditorTheme.accent.opacity(highlighted ? 1 : 0), lineWidth: 1.5)
                    }
            }
            .contentShape(Rectangle())
            .animation(reduceMotion ? nil : SpringMotion.standard, value: highlighted)
            .animation(reduceMotion ? nil : SpringMotion.micro, value: hovered)
        }
        .buttonStyle(.plain)
        .help(folder.name)
        .onHover { hovered = $0 }
        .onDrop(of: acceptsFiles ? EditorMediaDrag.types : [EditorMediaDrag.mediaType, EditorMediaDrag.recordingType],
                isTargeted: $highlighted, perform: drop)
    }
}

struct FolderNameField: View {
    let folder: MediaFolderIndex.Folder
    let finish: (String?) -> Void

    var body: some View {
        EditorInlineNameField(id: folder.id, name: folder.name, label: "文件夹名称", finish: finish)
    }
}

/// Keep the insertion point in the row and select the old name after the
/// source menu has stopped tracking. Return and blur commit, Escape discards.
struct EditorInlineNameField: View {
    let id: UUID
    let name: String
    let label: String
    var draftChanged: ((String) -> Void)? = nil
    let finish: (String?) -> Void

    var body: some View {
        InlineName(name: name, label: label, draftChanged: draftChanged, finish: finish)
            .id(id)
            .padding(.horizontal, 5)
            .frame(maxWidth: .infinity).frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 5).fill(EditorTheme.panelRaised))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(EditorTheme.accent, lineWidth: 1.5))
    }

    private struct InlineName: NSViewRepresentable {
        let name: String
        let label: String
        let draftChanged: ((String) -> Void)?
        let finish: (String?) -> Void

        func makeNSView(context: Context) -> Field {
            let field = Field()
            field.stringValue = name
            field.finish = finish
            field.delegate = field
            field.isBordered = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.font = .systemFont(ofSize: 12, weight: .medium)
            field.cell?.usesSingleLineMode = true
            field.cell?.isScrollable = true
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            field.setAccessibilityLabel(appLocalized(label))
            return field
        }

        func updateNSView(_ field: Field, context: Context) {
            field.isEnabled = context.environment.isEnabled
            field.draftChanged = draftChanged
            field.finish = finish
        }

        final class Field: NSTextField, NSTextFieldDelegate {
            var draftChanged: ((String) -> Void)?
            var finish: ((String?) -> Void)?

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                guard window != nil else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.window != nil else { return }
                    self.selectText(nil)
                }
            }

            func controlTextDidChange(_ notification: Notification) {
                draftChanged?(stringValue)
            }

            func controlTextDidEndEditing(_ notification: Notification) {
                let callback = finish
                finish = nil
                callback?(stringValue)
            }

            override func cancelOperation(_ sender: Any?) {
                let callback = finish
                finish = nil
                abortEditing()
                callback?(nil)
            }

            func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
                guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
                cancelOperation(nil)
                return true
            }
        }
    }
}

/// Only the existing back control and folder contents react to a pull.
/// The title, menu and all of the bin's controls keep their hit targets.
struct MediaFolderBackIndicator: View {
    let motion: InspectorMotion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        let progress = min(1, max(0, motion.fraction / InspectorSwipe.commitFraction))
        let travel = reduceMotion ? 0 : progress * (direction == .rightToLeft ? -1 : 1)
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(EditorTheme.accent.opacity(0.18 * progress))
            if !reduceMotion {
                Capsule().frame(width: 11 * progress, height: 1.5)
                    .offset(x: 0.5 * travel)
            }
            AppLineIcon(kind: .chevronLeft, size: 14)
                .offset(x: -2.5 * travel)
        }
        .frame(width: 24, height: 24)
        .contentShape(Rectangle())
    }
}

struct MediaFolderResultFeedback: ViewModifier {
    let motion: InspectorMotion

    func body(content: Content) -> some View {
        let progress = min(1, max(0, motion.fraction / InspectorSwipe.commitFraction))
        content.opacity(1 - 0.16 * progress)
    }
}

struct MediaFolderBackGesture: ViewModifier {
    let folderID: UUID?
    let motion: InspectorMotion
    let back: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .background {
                if let id = folderID {
                    EditorInspectorNavigationGestures(
                        motion: motion, canGoBack: true, canGoForward: false, canEscape: false,
                        onBack: back, onForward: {}, onSwipe: handle
                    )
                    .id(id)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { motion.width = $0 }
                }
            }
            .onChange(of: folderID) { _, _ in motion.fraction = 0 }
            .onDisappear { motion.fraction = 0 }
    }

    private func handle(_ event: InspectorSwipeEvent) {
        guard folderID != nil else { return }
        switch event {
        case let .progress(.back, progress):
            motion.fraction = progress
        case let .ended(.back, commit):
            if commit {
                motion.fraction = 0
                back()
            } else {
                withAnimation(reduceMotion ? nil : SpringMotion.settle) { motion.fraction = 0 }
            }
        default:
            break
        }
    }
}
