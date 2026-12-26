import AppKit
import SwiftUI

/// The ruler, keyboard and panel all address the same source markers.
struct EditorMarkerListControl: View {
    let markerKey: EditorKeyChord
    let markers: [EditorRecordingMarker]
    let hasHidden: Bool
    let canMark: Bool
    let isMarked: Bool
    let toggle: () -> Void
    let seek: (EditorRecordingMarker) -> Void
    let remove: (UUID) -> Void
    let clearAll: () -> Void
    @State private var isPresented = false

    private var markerHelp: String {
        let hint = appLocalized("在播放头添加或移除录制标记")
        return markerKey == .unassigned ? hint : hint + " (\(markerKey.label))"
    }

    private var emptyHint: String {
        if !canMark { return appLocalized("移到主轨片段上添加标记") }
        if hasHidden { return appLocalized("标记所在素材已被剪掉，恢复剪辑后可重新定位") }
        if markerKey == .unassigned { return appLocalized("双击时间尺添加标记") }
        return String(format: appLocalized("双击时间尺或按 %@ 添加标记"), markerKey.label)
    }

    var body: some View {
        Button { isPresented.toggle() } label: {
            AppLineIcon(kind: .bookmark, size: 14)
                .foregroundStyle(isMarked || isPresented ? EditorTheme.focus : EditorTheme.secondaryText)
                .frame(width: 28, height: 28)
                .background(isPresented ? EditorTheme.selectionWash : .clear,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 7, showsHover: !isPresented))
        .editorPopoverKeyboardEntry { isPresented = true }
        .editorPopover(isPresented: $isPresented) { card }
        .help(markerHelp)
        .accessibilityLabel(appLocalized("录制标记"))
        .accessibilityValue(String(markers.count))
        .accessibilityIdentifier("editor.timeline.markers")
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(appLocalized("录制标记")).font(.appUI(size: 14, weight: .semibold))
                Text(String(markers.count)).font(EditorTypography.caption.monospacedDigit())
                    .foregroundStyle(EditorTheme.secondaryText)
                Spacer(minLength: 4)
                Button { isPresented = false } label: {
                    AppLineIcon(kind: .close, size: 12).frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.editorToolbarPress)
                .foregroundStyle(EditorTheme.secondaryText)
                .accessibilityLabel(appLocalized("关闭标记列表"))
            }
            .padding(.horizontal, 7)
            Button {
                toggle()
            } label: {
                HStack(spacing: 7) {
                    AppLineIcon(kind: isMarked ? .trash : .plus, size: 14)
                    Text(appLocalized(isMarked ? "删除录制标记" : "添加录制标记"))
                        .font(.appUI(size: 12, weight: .medium))
                    Spacer(minLength: 6)
                    if markerKey != .unassigned {
                        Text(markerKey.label).font(EditorTypography.caption).foregroundStyle(EditorTheme.secondaryText)
                    }
                }
                .padding(.horizontal, 10).frame(height: 32)
                .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.editorToolbarPress)
            .disabled(!canMark)
            .accessibilityIdentifier("editor.timeline.toggleMarker")
            if !canMark || markers.isEmpty {
                Text(emptyHint)
                    .font(EditorTypography.helper).foregroundStyle(EditorTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 7).padding(.vertical, 4)
            }
            if !markers.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(markers) { item in
                            EditorMarkerListRow(item: item, select: {
                                isPresented = false
                                seek(item)
                            }, remove: { remove(item.marker.id) }, clearAll: {
                                isPresented = false
                                clearAll()
                            })
                        }
                    }
                }
                .scrollIndicators(.automatic)
                .frame(height: min(CGFloat(markers.count) * 44 - 3, 261))
            }
        }
        .foregroundStyle(EditorTheme.primaryText)
        .padding(10)
        .frame(width: markers.contains { $0.outputEnd > $0.outputTime } ? 338 : 274)
    }
}

private struct EditorMarkerListRow: View {
    let item: EditorRecordingMarker
    let select: () -> Void
    let remove: () -> Void
    let clearAll: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 0) {
            Button(action: select) {
                HStack(spacing: 9) {
                    AppLineIcon(kind: .bookmark, size: 15)
                        .foregroundStyle(EditorTheme.focus)
                    Text(item.label).font(.appUI(size: 12, weight: .medium)).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 6)
                    Text(item.timestamp).fixedSize()
                        .font(.appUI(size: 11, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background(EditorTheme.chrome(0.035), in: RoundedRectangle(cornerRadius: 4))
                    AppLineIcon(kind: .chevronLeft, size: 11).rotationEffect(.degrees(180))
                        .foregroundStyle(EditorTheme.chrome(0.38))
                }
                .padding(.leading, 12).padding(.trailing, 8).frame(height: 41)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .appKeyboardFocus(in: RoundedRectangle(cornerRadius: 6))
            .accessibilityLabel(item.label + " · " + item.timestamp)
            Button(action: remove) {
                AppLineIcon(kind: .trash, size: 13)
                    .foregroundStyle(EditorTheme.chrome(hovered ? 0.55 : 0.28))
                    .frame(width: 24, height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .appKeyboardFocus(in: RoundedRectangle(cornerRadius: 4))
            .help(appLocalized("删除录制标记"))
            .accessibilityLabel(appLocalized("删除录制标记") + " · " + item.label)
            .padding(.trailing, 5)
        }
        .background(EditorTheme.chrome(hovered ? EditorStateWash.hover : 0), in: RoundedRectangle(cornerRadius: 6))
        .contextMenu {
            Button(appLocalized("跳转到标记"), action: select)
            Button(appLocalized("删除录制标记"), role: .destructive, action: remove)
            Divider()
            Button(appLocalized("清除所有标记"), role: .destructive, action: clearAll)
        }
        .onHover { hovered = $0 }
    }
}
