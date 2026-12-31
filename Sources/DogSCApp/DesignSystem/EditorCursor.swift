import AppKit
import QuartzCore
import SwiftUI

private struct EditorCursorModifier: ViewModifier {
    let cursor: NSCursor
    @State private var pushed = false

    func body(content: Content) -> some View {
        content
            .onHover { inside in
                if inside, !pushed {
                    cursor.push()
                    pushed = true
                } else if !inside, pushed {
                    NSCursor.pop()
                    pushed = false
                }
            }
            .onDisappear {
                if pushed {
                    NSCursor.pop()
                    pushed = false
                }
            }
    }
}

extension View {
    func editorCursor(_ cursor: NSCursor) -> some View {
        modifier(EditorCursorModifier(cursor: cursor))
    }
}

struct EditorCanvasHandle: View {
    private let color = EditorTheme.selectionTint
    var active = false
    var size: CGFloat = 10
    @State private var hovered = false

    var body: some View {
        RoundedRectangle(cornerRadius: 2, style: .continuous)
            .fill(active || hovered ? color : .white)
            .overlay(RoundedRectangle(cornerRadius: 2, style: .continuous).strokeBorder(active || hovered ? .white : color, lineWidth: 1.5))
            .frame(width: size, height: size)
            .shadow(color: .black.opacity(0.3), radius: 1.5, y: 0.5)
            .scaleEffect(SpringMotion.reducesMotion ? 1 : active ? 1.18 : hovered ? 1.1 : 1)
            .animation(SpringMotion.standard, value: active)
            .animation(SpringMotion.snappy, value: hovered)
            .frame(width: 26, height: 26)
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
            .editorCursor(.crosshair)
    }
}

extension View {
    func editorClipDragFeedback(_ dragged: Bool, radius: CGFloat = 6) -> some View {
        background {
            if dragged {
                let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
                shape.fill(.black.opacity(0.09)).offset(y: 2)
                shape.fill(.black.opacity(0.045)).offset(y: 4)
                shape.fill(.black.opacity(0.025)).offset(y: 6)
            }
        }
        .animation(RecorderMotion.reduces ? nil : .spring(response: 0.20, dampingFraction: 0.86)) { layer in
            layer.offset(y: dragged && !RecorderMotion.reduces ? -2 : 0)
        }
    }

    func editorTimelineEdits() -> some View {
        transaction { transaction in
            transaction.animation = nil
        }
    }
}

@MainActor
final class EditorInputDisplayCache: NSObject {
    static let shared = EditorInputDisplayCache()
    typealias Target = (screen: NSScreen, maximumRate: Int)
    private weak var window: NSWindow?
    private var target: Target?

    override init() {
        super.init()
        for name in [NSWindow.didChangeScreenNotification, NSWindow.willCloseNotification,
                     NSApplication.didChangeScreenParametersNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(displayChanged(_:)), name: name, object: nil)
        }
    }

    func resolve(for window: NSWindow?) -> Target? {
        if self.window === window, let target { return target }
        guard let screen = window?.screen ?? NSScreen.main else { return nil }
        let next = (screen, max(screen.maximumFramesPerSecond, 1))
        self.window = window
        target = next
        return next
    }

    @objc private func displayChanged(_ note: Notification) {
        if let changed = note.object as? NSWindow, let window, changed !== window { return }
        target = nil
    }
}

@MainActor
final class EditorDragFrameCoalescer: NSObject {
    static let shared = EditorDragFrameCoalescer()

    private let updates = EditorDragFrameQueue()
    private var link: CADisplayLink?
    private weak var linkedScreen: NSScreen?

    func submit(file: String = #fileID, line: Int = #line, _ work: @escaping () -> Void) {
        guard let (screen, maximumRate) = EditorInputDisplayCache.shared.resolve(for: NSApp?.keyWindow) else {
            work()
            return
        }
        let rate = max(Double(maximumRate), 60)
        guard updates.enqueue(file: file, line: line, now: CACurrentMediaTime(), rate: rate, work) else { return }
        if let link, linkedScreen === screen, link.preferredFrameRateRange.preferred == Float(rate) {
            link.isPaused = false
            return
        }
        link?.invalidate()
        let link = screen.displayLink(target: self, selector: #selector(displayLinkDidFire(_:)))
        let frameRate = Float(rate)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: frameRate, maximum: frameRate, preferred: frameRate)
        link.add(to: .main, forMode: .common)
        self.link = link
        linkedScreen = screen
    }

    @objc private func displayLinkDidFire(_ link: CADisplayLink) {
        flush()
    }

    func flush() {
        link?.isPaused = true
        updates.flush(at: CACurrentMediaTime())
    }
}

@MainActor
final class EditorDragFrameQueue {
    private struct Site: Hashable {
        let file: String
        let line: Int
    }
    private var pending: [Site: () -> Void] = [:]
    private var order: [Site] = []
    private var lastFlushTime: CFTimeInterval = -.infinity

    func enqueue(file: String, line: Int, now: CFTimeInterval, rate: Double, _ work: @escaping () -> Void) -> Bool {
        if pending.isEmpty && now - lastFlushTime >= 0.80 / rate {
            lastFlushTime = now
            work()
            return false
        }
        let key = Site(file: file, line: line)
        if pending.updateValue(work, forKey: key) == nil { order.append(key) }
        return true
    }

    func flush(at now: CFTimeInterval) {
        guard !pending.isEmpty else { return }
        lastFlushTime = now
        let keys = order
        let works = pending
        order.removeAll(keepingCapacity: true)
        pending.removeAll(keepingCapacity: true)
        for key in keys { works[key]?() }
    }
}
