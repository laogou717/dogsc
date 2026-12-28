import RecorderCore
import SwiftUI

/// The editor reserves the same footer for playback and inline cropping.
struct EditorCropTransportControls<Clock: View>: View {
    let store: EditorStore
    @Binding var draft: NormalizedCrop
    let width: CGFloat
    let stacked: Bool
    let onReset: () -> Void
    let onCancel: () -> Void
    let onConfirm: () -> Void
    @ViewBuilder let clock: () -> Clock
    @State private var options = false
    private var session: EditorCropSession { store.cropSession }

    var body: some View {
        let row = EditorMonitorBarLayout(width: width)
        if stacked {
            VStack(spacing: EditorCanvasBarMetrics.gap) {
                row {
                    clock()
                    EditorCropPreviewButton(session: session, compact: width < 400)
                    scope
                }
                EditorMonitorBarLayout(width: width, height: EditorCanvasBarMetrics.tools) {
                    framing
                    pixels
                    actions
                }
            }
        } else {
            row {
                HStack(spacing: 6) {
                    clock()
                    EditorToolbarDivider()
                    framing
                }
                EditorCropPreviewButton(session: session, compact: false)
                HStack(spacing: 10) {
                    pixels
                    scope
                    actions
                }
            }
        }
    }

    private var scope: some View {
        HStack(spacing: 0) {
            if session.offersChoice {
                EditorCropScopeControl(store: store).frame(width: width < 510 ? 145 : 172)
            } else {
                EditorCropFollowControl(session: session, compact: width < 360)
            }
        }
    }

    private var framing: some View {
        HStack(spacing: 4) {
            Button { options.toggle() } label: {
                HStack(spacing: 6) {
                    AppLineIcon(kind: .crop, size: 15)
                    if width >= 450 {
                        Text(appLocalized(session.aspect.title))
                            .font(.appUI(size: 12, weight: .semibold))
                    }
                    AppLineIcon(kind: .chevronDown, size: 11)
                        .rotationEffect(.degrees(options ? 180 : 0))
                        .animation(SpringMotion.snappy, value: options)
                }
                .padding(.horizontal, 8).frame(height: 28)
                .foregroundStyle(EditorTheme.focus)
                .background(EditorTheme.selectionWash, in: RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.editorToolbarPress)
            .help(appLocalized("裁切比例与像素边距"))
            .accessibilityLabel(appLocalized("裁切比例与像素边距"))
            .accessibilityValue(appLocalized(session.aspect.title))
            .accessibilityIdentifier("editor.crop.options")
            .editorPopoverKeyboardEntry { options = true }
            .editorContentSizedPopover(isPresented: $options, width: 336) {
                if options {
                    EditorCropInspector(cropDraft: $draft, store: store, isQuickPanel: true)
                        .padding(.horizontal, 16).padding(.bottom, 10)
                }
            }

            Button {
                withAnimation(SpringMotion.fade) { session.showsGrid.toggle() }
            } label: {
                AppLineIcon(kind: .grid, size: 15)
                    .foregroundStyle(session.showsGrid ? EditorTheme.focus : EditorTheme.secondaryText)
                    .frame(width: 28, height: 28)
                    .background(session.showsGrid ? EditorTheme.selectionWash : .clear, in: RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.editorToolbarPress)
            .disabled(session.isPreviewing)
            .help(appLocalized("构图参考线，仅预览"))
            .accessibilityLabel(appLocalized("构图参考线"))
            .accessibilityAddTraits(session.showsGrid ? .isSelected : [])
            .accessibilityIdentifier("editor.crop.grid")

            Button(action: onReset) {
                AppLineIcon(kind: .refresh, size: 15).frame(width: 28, height: 28)
            }
            .buttonStyle(.editorToolbarPress)
            .disabled((session.liveCrop ?? draft).clamped() == .full && session.aspect == .free)
            .help(appLocalized("还原为完整画面"))
            .accessibilityLabel(appLocalized("还原为完整画面"))
            .accessibilityIdentifier("editor.crop.reset")
        }
    }

    private var pixels: some View {
        Text(EditorCropGeometry.pixelSizeText(session.liveCrop ?? draft, source: session.sourceSize))
            .font(.appUI(size: 12, weight: .semibold).monospacedDigit())
            .foregroundStyle(EditorTheme.secondaryText)
            .accessibilityIdentifier("editor.crop.pixels")
    }

    private var actions: some View {
        HStack(spacing: 5) {
            Button(action: onCancel) {
                Text(appLocalized("取消")).font(.appUI(size: 12, weight: .medium))
                    .padding(.horizontal, 7).frame(height: 28)
            }
            .buttonStyle(.editorToolbarPress)
            .help(appLocalized("取消裁切（Esc）"))
            .accessibilityIdentifier("editor.crop.cancel")

            Button(action: onConfirm) {
                HStack(spacing: 5) {
                    AppLineIcon(kind: .check, size: 14)
                    if width >= 435 { Text(appLocalized("完成")) }
                }
            }
            .buttonStyle(.editorPrimary(minHeight: 29))
            .help(appLocalized("完成裁切（↩）"))
            .accessibilityLabel(appLocalized("完成裁切（↩）"))
            .accessibilityIdentifier("editor.crop.confirm")
        }
    }
}

struct EditorCropPreviewButton: View {
    let session: EditorCropSession
    let compact: Bool

    var body: some View {
        let title = appLocalized(session.isPreviewing ? "继续裁切" : "预览选区")
        Button { session.togglePreview() } label: {
            HStack(spacing: 6) {
                AppLineIcon(kind: session.isPreviewing ? .crop : .eye, size: 15)
                if !compact { Text(title) }
            }
            .foregroundStyle(session.isPreviewing ? EditorTheme.focus : EditorTheme.primaryText)
            .contentTransition(.opacity)
        }
        .buttonStyle(.editorQuiet)
        .help(title + "  " + appLocalized("空格"))
        .accessibilityLabel(title)
        .accessibilityIdentifier("editor.crop.preview")
    }
}

struct EditorCropFollowControl: View {
    let session: EditorCropSession
    let compact: Bool

    var body: some View {
        let title = appLocalized("画布跟随")
        let value = Binding(get: { session.canFollow && session.followsCrop },
                            set: { session.followsCrop = $0 })
        HStack(spacing: 8) {
            if !compact { Text(title).font(EditorTypography.helper).foregroundStyle(EditorTheme.secondaryText) }
            EditorToggle(isOn: value)
                .accessibilityLabel(title)
                .accessibilityIdentifier("editor.crop.follow")
        }
        .help(appLocalized("同时改变整个工程的画布比例"))
    }
}

struct EditorCropScopeControl: View {
    let store: EditorStore
    var body: some View {
        let session = store.cropSession
        EditorSegmentedControl(
            options: EditorCropInspector.Choice.allCases,
            title: { $0.title },
            optionHelp: { $0.help },
            selection: Binding(
                get: { session.isSegmentOnly ? .segment : .recording },
                set: { session.setSegmentOnly($0 == .segment, in: store) }
            )
        )
        .accessibilityIdentifier("editor.crop.scope")
    }
}
