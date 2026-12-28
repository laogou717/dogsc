import AppKit
import RecorderCore
import SwiftUI

@MainActor
private struct TimelinePreviewAction {
    let title: String
    let perform: () -> Void
}

private final class TimelinePreviewMenuItem: NSMenuItem {
    private let invoke: () -> Void

    @MainActor init(_ item: TimelinePreviewAction) {
        invoke = item.perform
        super.init(title: item.title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError() }
    @objc private func run() { invoke() }
}

extension EditorTimelineView {
    private func previewActions(_ times: [Range<TimeInterval>], title: String) -> [TimelinePreviewAction] {
        let cache = playbackController.timelinePreviews
        let ranges = TimelinePreviewRange.frames(times)
        guard !ranges.isEmpty else { return [] }
        if cache.busy {
            return [.init(title: appLocalized("取消预渲染")) { cache.cancel() }]
        }
        guard !context.exporter.preparation.exporting, !WindowCoordinator.captureNeedsPriority else { return [] }
        var actions: [TimelinePreviewAction] = []
        let missing = TimelinePreviewRange.subtract(cache.ready, from: ranges)
        if !missing.isEmpty {
            actions.append(.init(title: appLocalized(title)) {
                cache.start(.render(ranges)) { message in onError(message) }
            })
        }
        if missing != ranges {
            actions.append(.init(title: appLocalized("清除预渲染")) {
                cache.start(.clear(ranges)) { message in onError(message) }
            })
        }
        return actions
    }

    @ViewBuilder func previewMenu(times: [Range<TimeInterval>], multiple: Bool = false) -> some View {
        let actions = previewActions(times, title: multiple ? "预渲染所选范围" : "预渲染此片段")
        if !actions.isEmpty {
            Divider()
            ForEach(actions, id: \.title) { action in
                Button(action.title, action: action.perform)
            }
        }
    }

    func previewMenu(clicked: EditorSelection? = nil) -> some View {
        let targets = timelineCopyTargets(clicked: clicked)
        let bands = rulerSelection(for: targets)
        return previewMenu(times: bands.filter { $0.end > $0.start }.map { $0.start..<$0.end },
                           multiple: targets.count > 1)
    }

    func addMarkerPreviewItems(_ menu: NSMenu, marker: EditorRecordingMarker) {
        guard marker.outputEnd > marker.outputTime else { return }
        let actions = previewActions([marker.outputTime..<marker.outputEnd], title: "预渲染标记范围")
        if !actions.isEmpty {
            menu.addItem(.separator())
            for action in actions { menu.addItem(TimelinePreviewMenuItem(action)) }
            menu.addItem(.separator())
        }
    }
}

struct TimelinePreviewStrip: View {
    let cache: TimelinePreviewCache
    let viewport: ClosedRange<CGFloat>
    let pointsPerSecond: CGFloat

    var body: some View {
        let ready = cache.ready
        let pending = cache.pending
        let writing = cache.writing
        let scale = pointsPerSecond / CGFloat(TimelinePreviewRange.fps)
        Canvas { context, size in
            func paint(_ ranges: [Range<Int>], color: Color) {
                for range in ranges {
                    let x = max(0, CGFloat(range.lowerBound) * scale - viewport.lowerBound)
                    let end = min(size.width, CGFloat(range.upperBound) * scale - viewport.lowerBound)
                    guard end > x else { continue }
                    let rect = CGRect(x: x, y: 0, width: end - x, height: size.height)
                    context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(color))
                }
            }
            paint(ready, color: Color(nsColor: .systemGreen))
            paint(pending, color: EditorTheme.accent.opacity(0.4))
            if let writing { paint([writing], color: EditorTheme.accent) }
        }
        .frame(width: max(1, viewport.upperBound - viewport.lowerBound), height: 2)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
