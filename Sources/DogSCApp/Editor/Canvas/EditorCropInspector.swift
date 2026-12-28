import RecorderCore
import SwiftUI

/// 裁切 inspector: a ratio lock, the four margins as two paired number rows,
/// the resulting size, and 还原. Every edit writes the crop draft; the parent
/// interaction commits or cancels it as a whole.
struct EditorCropInspector: View {
    @Binding var cropDraft: NormalizedCrop
    let store: EditorStore
    var isQuickPanel = false
    private var session: EditorCropSession { store.cropSession }
    private var displayCrop: NormalizedCrop { session.liveCrop ?? cropDraft }
    private var sourcePixelSize: CGSize { session.sourceSize }
    @State private var editOrigin: NormalizedCrop?

    enum Choice: Hashable, CaseIterable {
        case recording
        case segment

        var title: String { self == .recording ? "整份录制" : "仅这一段" }
        var help: String {
            self == .recording
                ? "这份录制的每一处都用同一个裁切"
                : "只有这一段用这个裁切，其余仍跟随整份录制"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if session.offersChoice && !isQuickPanel {
                EditorInspectorSection("范围", icon: .fit) {
                    EditorCropScopeControl(store: store)
                    Text(session.isSegmentOnly
                        ? String(format: appLocalized("仅第 %lld 段使用此裁切。"), Int64(session.segmentNumber))
                        : appLocalized("已单独裁切的其他片段保留各自的选区。"))
                        .font(.appUI(size: 11))
                        .foregroundStyle(EditorTheme.tertiaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            EditorInspectorSection("比例", icon: .aspect) {
                EditorSegmentedControl(
                    options: EditorCropAspect.allCases,
                    title: { $0.title },
                    optionHelp: { $0.help },
                    selection: Binding(
                        get: { session.aspect },
                        set: { session.choose($0, draft: $cropDraft) }
                    )
                )
                .accessibilityIdentifier("editor.crop.aspect")
            }

            EditorInspectorSection("边距", icon: .layout) {
                marginRow("水平", first: ("左", .left), second: ("右", .right), pixels: sourcePixelSize.width)
                marginRow("垂直", first: ("上", .top), second: ("下", .bottom), pixels: sourcePixelSize.height)
            }

            if session.offersChoice || isQuickPanel {
                EditorCropFollowControl(session: session, compact: false)
                    .disabled(!session.canFollow)
                    .padding(.top, 10)
            }
            if !isQuickPanel { footer }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: EditorPropertyRowMetrics.gap) {
                Text(appLocalized("裁切后尺寸"))
                    .foregroundStyle(EditorTheme.tertiaryText)
                Spacer(minLength: 0)
                Text(EditorCropGeometry.pixelSizeText(displayCrop, source: sourcePixelSize))
                    .font(.appUI(size: 12, design: .monospaced))
                    .foregroundStyle(EditorTheme.secondaryText)
                    .contentTransition(.numericText())
            }
            .font(.appUI(size: 12))
            .frame(height: 22)
            .accessibilityElement(children: .combine)

            Button {
                withAnimation(SpringMotion.standard) {
                    session.aspect = .free
                    cropDraft = .full
                }
            } label: {
                HStack(spacing: 6) {
                    AppLineIcon(kind: .refresh, size: 13)
                    Text(appLocalized("还原"))
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.editorQuiet)
            .disabled(displayCrop.clamped() == .full)
            .help(appLocalized("还原为完整画面"))
            .accessibilityIdentifier("editor.crop.inspector-reset")

            Text(appLocalized("在画面上拖动边缘或四角，拖动框内可整体移动。"))
                .font(.appUI(size: 11))
                .foregroundStyle(EditorTheme.tertiaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 12)
    }

    // MARK: Margins

    private func marginRow(
        _ title: String,
        first: (title: String, edge: CropEdge),
        second: (title: String, edge: CropEdge),
        pixels: CGFloat
    ) -> some View {
        HStack(spacing: EditorPropertyRowMetrics.gap) {
            Text(appLocalized(title))
                .font(.appUI(size: 13))
                .foregroundStyle(EditorTheme.secondaryText)
                .frame(width: EditorPropertyRowMetrics.labelWidth, alignment: .leading)
            EditorPairedParameterReadouts(
                first: marginValue(first.title, edge: first.edge, pixels: pixels),
                second: marginValue(second.title, edge: second.edge, pixels: pixels),
                onChanged: { a, b in
                    setMargins(first.edge, Int(a.rounded()), second.edge, Int(b.rounded()), pixels: pixels)
                },
                onEnded: { editOrigin = nil },
                onCancelled: {
                    if let editOrigin { cropDraft = editOrigin }
                    editOrigin = nil
                },
                onEditingChanged: { editing in
                    if editing { editOrigin = cropDraft.clamped() }
                }
            )
        }
        .frame(height: EditorPropertyRowMetrics.height)
    }

    private func marginValue(_ title: String, edge: CropEdge, pixels: CGFloat) -> EditorPairedParameterValue {
        let value = Double(pixelValue(edge, pixels: pixels))
        return EditorPairedParameterValue(
            title: title,
            accessibilityTitle: appLocalized("裁切") + " · " + appLocalized(title),
            value: value,
            range: 0...Double(max(maximumPixelValue(edge, pixels: pixels), 0)),
            displayText: "\(Int(value))",
            inputFormat: .points
        )
    }

    private func setMargins(_ a: CropEdge, _ aValue: Int, _ b: CropEdge, _ bValue: Int, pixels: CGFloat) {
        // Typed margins are exact; a ratio lock would fight them.
        if session.aspect != .free { session.aspect = .free }
        let dimension = max(Double(pixels), 1)
        let minimum = EditorCropGeometry.minimumFraction(for: pixels)
        let current = cropDraft.clamped()
        var edges: [CropEdge: Double] = [
            .left: current.left, .right: current.right,
            .top: current.top, .bottom: current.bottom,
        ]
        let opposite: [CropEdge: CropEdge] = [.left: .right, .right: .left, .top: .bottom, .bottom: .top]
        for (edge, raw) in [(a, aValue), (b, bValue)] {
            let normalized = min(max(Double(raw) / dimension, 0), 1)
            let other = edges[opposite[edge]!] ?? 0
            edges[edge] = min(normalized, max(1 - other - minimum, 0))
        }
        cropDraft = .fromEdges(
            left: edges[.left] ?? 0, right: edges[.right] ?? 0,
            top: edges[.top] ?? 0, bottom: edges[.bottom] ?? 0
        )
    }

    private func pixelValue(_ edge: CropEdge, pixels: CGFloat) -> Int {
        let crop = displayCrop.clamped()
        let value: Double = switch edge {
        case .left: crop.left
        case .right: crop.right
        case .top: crop.top
        case .bottom: crop.bottom
        }
        return max(Int((value * Double(max(pixels, 1))).rounded()), 0)
    }

    private func maximumPixelValue(_ edge: CropEdge, pixels: CGFloat) -> Int {
        let dimension = max(Double(pixels), 1)
        let crop = displayCrop.clamped()
        let opposite: Double = switch edge {
        case .left: crop.right
        case .right: crop.left
        case .top: crop.bottom
        case .bottom: crop.top
        }
        let minimum = EditorCropGeometry.minimumFraction(for: pixels)
        return max(Int(((1 - opposite - minimum) * dimension).rounded()), 0)
    }
}
