import Observation
import SwiftUI

/// Context menus retain their actions while the grid is rebuilt. All actions
/// read the same live selection instead of a card's earlier value snapshot.
@MainActor
@Observable
final class EditorMediaSelection {
    var showsLegacyRecordingAssets = false
    @ObservationIgnored private var anchor: UUID?
    var ids: Set<UUID> = [] {
        didSet {
            if ids.count <= 1 { anchor = ids.first }
            else if let anchor, !ids.contains(anchor) { self.anchor = nil }
        }
    }

    func select(_ id: UUID, in order: @autoclosure () -> [UUID], modifiers: NSEvent.ModifierFlags) {
        if modifiers.contains(.shift) {
            let visible = order()
            if let start = anchor ?? visible.first(where: ids.contains),
               let range = EditorRangeSelection.span(from: start, through: id, in: visible) {
                ids = modifiers.contains(.command) ? ids.union(range) : range
                anchor = start
                return
            }
        }
        if modifiers.contains(.command) {
            if !ids.insert(id).inserted { ids.remove(id) }
            else { anchor = id }
        } else {
            ids = [id]
        }
    }

    func targets(for id: UUID) -> Set<UUID> { ids.contains(id) ? ids : [id] }
}

/// The caller supplies display order, including any filtering or sorting.
enum EditorRangeSelection {
    static func span<ID: Hashable>(from start: ID, through end: ID, in order: [ID]) -> Set<ID>? {
        guard let a = order.firstIndex(of: start), let b = order.firstIndex(of: end) else { return nil }
        return Set(order[min(a, b)...max(a, b)])
    }
}

struct EditorMediaItemFrames: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct EditorMediaContentTop: PreferenceKey {
    static let defaultValue = CGFloat.infinity
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = min(value, nextValue()) }
}

/// Only the box observes pointer movement; media tiles update on selection changes.
@MainActor
@Observable
final class EditorMediaMarquee {
    private(set) var rect: CGRect?
    var isActive: Bool { rect != nil }
    @ObservationIgnored private var start = CGPoint.zero
    @ObservationIgnored private var base: Set<UUID> = []
    @ObservationIgnored private var frames: [UUID: CGRect] = [:]

    func begin(at start: CGPoint, base: Set<UUID>, frames: [UUID: CGRect]) {
        self.start = start; self.base = base; self.frames = frames
        rect = CGRect(origin: start, size: .zero)
    }

    func update(to point: CGPoint) -> Set<UUID> {
        let box = CGRect(x: min(start.x, point.x), y: min(start.y, point.y),
                         width: abs(point.x - start.x), height: abs(point.y - start.y))
        rect = box
        return base.union(frames.compactMap { box.intersects($0.value) ? $0.key : nil })
    }

    func end() { rect = nil; frames = [:]; base = [] }
}

struct EditorMediaMarqueeOverlay: View {
    let marquee: EditorMediaMarquee
    var body: some View {
        if let rect = marquee.rect {
            RoundedRectangle(cornerRadius: 4)
                .fill(EditorTheme.selectionWash)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(EditorTheme.accent, lineWidth: 1))
                .frame(width: rect.width, height: rect.height)
                .offset(x: rect.minX, y: rect.minY)
                .allowsHitTesting(false)
        }
    }
}

enum MediaBinSpacing {
    static let edge: CGFloat = 14
    static let columns: CGFloat = 14
    static let rows: CGFloat = 18
    static let list: CGFloat = 14
}
