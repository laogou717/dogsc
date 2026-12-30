import SwiftUI

/// Locations stay in the library's content space, including when the list
/// scrolls. A project never leaves the window as a pasteboard path or URL.
@MainActor @Observable
final class LibraryProjectDrag {
    static let space = "project-library-content"
    private(set) var item: LibraryProject?
    private(set) var ids = Set<String>()
    private(set) var image: CGImage?
    private(set) var location = CGPoint.zero
    private(set) var target: UUID?
    private(set) var atTopEdge = false
    @ObservationIgnored var targets: [UUID: CGRect] = [:] {
        didSet {
            if item != nil { target = folder(at: location) }
        }
    }
    @ObservationIgnored var bounds = CGRect.zero
    @ObservationIgnored private var cancelled = false

    var isDragging: Bool { item != nil || cancelled }

    func update(_ project: LibraryProject, image: CGImage?, selection: LibrarySelection, at point: CGPoint) {
        guard !cancelled else { return }
        if item == nil {
            if !selection.ids.contains(project.id) { selection.select(project.id) }
            ids = selection.ids
            item = project
            self.image = image
        }
        location = point
        let nearTop = point.y < 20 && bounds.contains(point)
        if nearTop != atTopEdge { atTopEdge = nearTop }
        let next = folder(at: point)
        if target != next { target = next }
    }

    func finish(at point: CGPoint, move: (Set<String>, UUID?) -> Void) {
        defer { reset() }
        if item != nil, let id = folder(at: point) { move(ids, id) }
    }

    func cancel() {
        guard item != nil else { return }
        reset()
        cancelled = true
    }

    func reset() {
        cancelled = false
        atTopEdge = false
        item = nil
        ids = []
        target = nil
        image = nil
    }

    private func folder(at point: CGPoint) -> UUID? {
        guard bounds.contains(point) else { return nil }
        return targets.first { $0.value.contains(point) }?.key
    }
}

struct LibraryFolderFrames: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

struct LibraryDragPreview: View {
    let drag: LibraryProjectDrag

    var body: some View {
        if let item = drag.item {
            HStack(spacing: 8) {
                ZStack {
                    EditorTheme.controlWell
                    if let image = drag.image {
                        Image(decorative: image, scale: 1).resizable().scaledToFill()
                    } else { AppLineIcon(kind: .projectCards, size: 19) }
                }.frame(width: 52, height: 30).clipShape(RoundedRectangle(cornerRadius: 6))
                Text(verbatim: item.title).lineLimit(1).truncationMode(.middle)
                    .font(.appUI(size: 12, weight: .medium)).foregroundStyle(EditorTheme.primaryText)
                if drag.ids.count > 1 {
                    Text(verbatim: String(drag.ids.count)).font(.appUI(size: 11, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(EditorTheme.onAccentFill)
                        .padding(.horizontal, 5).frame(minWidth: 20, minHeight: 20)
                        .background(EditorTheme.accent, in: Capsule()).fixedSize()
                }
            }
            .padding(6).padding(.trailing, 5).frame(maxWidth: 197, alignment: .leading)
            .fixedSize(horizontal: true, vertical: true)
            .background(EditorTheme.panelRaised, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 7, y: 3)
            .offset(x: drag.location.x + (drag.location.x + 211 < drag.bounds.width ? 14 : -211),
                    y: drag.location.y + (drag.location.y + 55 < drag.bounds.height ? 13 : -55))
            .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}
