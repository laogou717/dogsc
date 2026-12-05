import AppKit
import QuartzCore
import SwiftUI

/// The pointer says what a drag will do: resize arrows over edges and
/// bars, an open hand over things that move. Pushed on entry, popped on
/// exit or when the view goes away, so the stack never leaks.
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

/// The one handle every canvas object uses: a white square with the
/// selection accent as its rim. Its size never changes, so the point being
/// dragged stays exactly under the pointer; hover and drag fill it.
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
            .animation(SpringMotion.micro, value: hovered)
            .frame(width: 26, height: 26)
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
            .editorCursor(.crosshair)
    }
}

// MARK: - Clip motion on the timeline

extension View {
    /// Visual edges must remain at the authored times during move/snap/trim.
    /// Fade only the ink: a centre-anchored scale moves both endpoints away
    /// from the snapping guide and a drag shadow spills into the next lane.
    func editorClipDragFeedback(_ dragged: Bool) -> some View {
        opacity(dragged ? 0.9 : 1)
    }

    /// Add, split, delete and undo update at the authored positions. Do not
    /// inherit an ancestor's layout animation into clip bounds or offsets;
    /// local ink/hover and film/waveform animations can still run separately.
    func editorTimelineEdits() -> some View {
        transaction { transaction in
            transaction.animation = nil
        }
    }
}

// MARK: - Drag updates at the display rate

/// Pointer drags can deliver 120–1000 events a second, and each one used to
/// rebuild the editor's view graph (measured: ~65% of the main thread while
/// dragging a clip). This leading-edge coalescer executes the first event in
/// each display frame synchronously before Core Animation commits the current
/// frame (0 frames of added latency), while coalescing bursts from high-polling
/// mice (250–1000 Hz) onto the next display refresh. `onEnded` flushes first,
/// so the final position is always applied before the gesture finishes.
@MainActor
final class EditorDragFrameCoalescer: NSObject {
    static let shared = EditorDragFrameCoalescer()

    /// One pending update per call site: two gestures that are active at the
    /// same time (a drag and a simultaneous gesture) never overwrite each other.
    private var pending: [String: () -> Void] = [:]
    private var order: [String] = []
    private var link: CADisplayLink?
    private weak var linkedScreen: NSScreen?
    private var lastFlushTime: CFTimeInterval = 0

    func submit(file: String = #fileID, line: Int = #line, _ work: @escaping () -> Void) {
        guard let screen = NSApp?.keyWindow?.screen ?? NSScreen.main else {
            work()
            return
        }
        let now = CACurrentMediaTime()
        let rate = max(Double(screen.maximumFramesPerSecond), 60)
        // Execute immediately when we haven't flushed yet for the current
        // display frame (including the very first drag event and regular
        // 60/120 Hz trackpad/mouse updates), eliminating the 1–2 frame
        // deferral lag that previously made dragging feel half a beat behind.
        let minInterval = (1.0 / rate) * 0.80
        if pending.isEmpty && (now - lastFlushTime >= minInterval) {
            lastFlushTime = now
            work()
            return
        }
        let key = "\(file):\(line)"
        if pending.updateValue(work, forKey: key) == nil { order.append(key) }
        if let link, linkedScreen === screen { link.isPaused = false; return }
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
        guard !pending.isEmpty else { return }
        lastFlushTime = CACurrentMediaTime()
        let keys = order
        let works = pending
        order.removeAll(keepingCapacity: true)
        pending.removeAll(keepingCapacity: true)
        for key in keys { works[key]?() }
    }
}
