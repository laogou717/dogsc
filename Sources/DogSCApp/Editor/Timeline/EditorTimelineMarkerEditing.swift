import AppKit
import RecorderCore
import SwiftUI

extension EditorTimelineRulerPress {
    /// Option held at mouse-down is already claimed by range creation.
    /// Command/Shift, or Option pressed later, can still bypass the magnet.
    func markerSnapModifiers(_ modifiers: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        stretchesMarker ? modifiers.subtracting(.option) : modifiers
    }
}

extension EditorTimelineView {
    func handleMarkerPointer(_ press: EditorTimelineRulerPress, marker item: EditorRecordingMarker,
                             at point: CGPoint, width: CGFloat, duration: TimeInterval, ended: Bool,
                             modifiers: NSEvent.ModifierFlags) {
        let intent = EditorTimelineGestureIntent.marker(item.marker.id)
        if gestureOwnership.activeIntent == nil, !Self.isTimelinePointerDrag(from: press.start, to: point) {
            guard ended else { return }
            if press.stretchesMarker {
                guard item.marker.duration == nil else { return }
                // A click opens a real, editable range. A held drag instead
                // uses the original point as its anchor in either direction.
                let anchor = item.outputTime
                let length = min(2, duration)
                let space = duration - anchor
                let forward = space >= length || space >= anchor
                let start = forward ? anchor : max(0, anchor - length)
                let end = forward ? min(duration, anchor + length) : anchor
                commitMarkerRange(item, start: start, end: end, stretching: true)
            } else if !press.canToggleMarker {
                seekRecordingMarker(item)
            }
            return
        }
        guard width > 0, duration > 0, beginTimelineGesture(intent) else { return }
        defer { if ended { endTimelineGesture(intent) } }

        let scale = width / duration
        let delta = (point.x - press.start.x) / scale
        let startX = item.outputTime * scale, endX = item.outputEnd * scale
        let left = abs(press.start.x - startX), right = abs(press.start.x - endX)
        let inner = TimelineMarkerStrip.edgeHitWidth(span: endX - startX)
        let hitsGrip = (startX - 6...startX + inner).contains(press.start.x)
            || (endX - inner...endX + 6).contains(press.start.x)
        let stretch = press.stretchesMarker || (endX > startX && hitsGrip)
        // Keep the live cursor position continuous even when a single
        // frame spans many points. An exact magnetic alignment wins over
        // the frame grid, including cuts between ticks on retimed footage.
        func dragTime(from edge: TimeInterval, offsets: [TimeInterval] = [0]) -> TimeInterval {
            let proposed = min(max(edge + delta, 0), duration)
            let target = magneticTime(proposed, width: width, duration: duration,
                                      offsets: offsets, initial: offsets.map { edge + $0 },
                                      modifiers: press.markerSnapModifiers(modifiers))
            return ended && timelineSnap.targetTime == nil ? snappedTimelineTime(target) : target
        }

        let start: TimeInterval, end: TimeInterval
        if stretch {
            let anchor = left < right ? item.outputEnd : item.outputTime
            let target = dragTime(from: left < right ? item.outputTime : item.outputEnd)
            start = min(anchor, target)
            end = max(anchor, target)
        } else {
            let span = item.outputEnd - item.outputTime
            let target = dragTime(from: item.outputTime, offsets: [0, span])
            start = min(max(target, 0), max(duration - span, 0))
            end = start + span
        }
        timelineSnap.validate(edges: [start, end])
        guard ended else {
            rulerPress?.markerDraft = EditorRecordingMarker(previewing: item, range: start...end)
            return
        }
        commitMarkerRange(item, start: start, end: end, stretching: stretch)
    }

    private func commitMarkerRange(_ item: EditorRecordingMarker, start: TimeInterval, end: TimeInterval, stretching: Bool) {
        guard let target = RecordingMarkerTarget(map: timelineMap, at: start,
                                                  frameDuration: timelineFrameDuration, marks: []) else { return }
        let span = end - start
        let length = stretching ? (span >= timelineFrameDuration * 0.5 ? span : nil) : item.marker.duration
        let next = target.marker(id: item.marker.id, number: item.marker.number, duration: length, name: item.marker.name)
        updateRecordingMarker(item.marker, with: next, actionName: stretching ? "调整标记范围" : "移动录制标记")
        editorStore.timelineMarkerSelection = EditorRecordingMarker.occurrence(next.id, in: target.segmentID)
    }

    func renameRecordingMarker(_ item: EditorRecordingMarker, text: String) {
        let mark = item.marker
        let next = RecordingMarker(id: mark.id, sourceTime: mark.sourceTime, number: mark.number,
                                   sourceID: mark.sourceID, duration: mark.duration, name: text,
                                   insertedSourceID: mark.insertedSourceID)
        updateRecordingMarker(mark, with: next, actionName: "重命名标记")
    }

    private func updateRecordingMarker(_ original: RecordingMarker, with next: RecordingMarker, actionName: String) {
        guard original != next else { return }
        do {
            try editorStore.commitInteraction()
            var project = editorStore.project
            guard let index = project.recordingMarkers.firstIndex(of: original) else { return }
            project.recordingMarkers[index] = next
            try editorStore.replaceProject(with: project, actionName: actionName)
        } catch { onError(error.localizedDescription) }
    }
}

/// An editor in the marker lane follows the same scroll and zoom as the
/// bookmark. No second window, default button or global key equivalent.
final class TimelineMarkerNameField: NSTextField, NSTextFieldDelegate {
    let item: EditorRecordingMarker
    let backdrop: NSView = CompactBackdrop()
    var onFinish: ((String?) -> Void)?

    /// A range narrower than the field temporarily opens around its own
    /// center during editing. Only this drawing expands, never the times.
    private final class CompactBackdrop: NSView {
        override var isFlipped: Bool { true }
        override func draw(_ dirtyRect: NSRect) {
            SkyInk.sheet.setFill()
            bounds.fill()
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            let inset = TimelineMarkerStrip.hitRadius
            let strip = TimelineMarkerStrip(start: inset, end: bounds.maxX - inset, rightLimit: bounds.maxX)
            context.setFillColor(SkyInk.action.withAlphaComponent(0.12).cgColor)
            context.fill(strip.band)
            context.setFillColor(SkyInk.focus.cgColor)
            context.addPath(strip.caps)
            context.fillPath()
        }
    }

    static func editing(in window: NSWindow?) -> TimelineMarkerNameField? {
        // The shared field editor's owner is an NSTextField, even though
        // AppKit declares the delegate as an NSTextViewDelegate.
        guard let editor = window?.firstResponder as? NSTextView, editor.isFieldEditor,
              let owner = editor.delegate as AnyObject? as? TimelineMarkerNameField,
              owner.currentEditor() === editor else { return nil }
        return owner
    }

    init(item: EditorRecordingMarker) {
        self.item = item
        super.init(frame: .zero)
        // Select the displayed name, including the generated number. Typing
        // replaces it, and confirming it unchanged leaves an unnamed mark nil.
        stringValue = item.label
        setAccessibilityIdentifier("editor.timeline.markerName")
        setAccessibilityLabel(appLocalized("标记名称"))
        font = TimelineMarkerStrip.font
        alignment = .center
        textColor = SkyInk.title
        isBordered = false
        drawsBackground = false
        usesSingleLineMode = true
        cell?.isScrollable = true
        focusRingType = .none
        delegate = self
    }

    required init?(coder: NSCoder) { nil }

    func place(in strip: TimelineMarkerStrip, viewport: CGRect) {
        guard viewport.width > 2 * TimelineMarkerStrip.hitRadius + 8 else { return }
        let rect: CGRect
        if let space = strip.captionSpace(visible: viewport.minX...viewport.maxX) {
            rect = space
            backdrop.frame = .zero
        } else {
            let size = min(84, viewport.width)
            let center = (max(strip.start, viewport.minX) + min(strip.end, viewport.maxX)) / 2
            let x = min(max(center - size / 2, viewport.minX), viewport.maxX - size)
            backdrop.frame = CGRect(x: x, y: 0, width: size, height: TimelineMarkerStrip.height)
            rect = backdrop.frame.insetBy(dx: TimelineMarkerStrip.hitRadius + 4, dy: TimelineMarkerStrip.bandInset)
        }
        // AppKit top-aligns its single-line field editor. Center the native
        // line itself, not a taller rounded box around it.
        let height = intrinsicContentSize.height
        let target = CGRect(x: rect.minX, y: (rect.midY - height / 2).rounded(),
                            width: rect.width, height: height)
        if frame != target { frame = target }
    }

    func finish(save: Bool) {
        guard let handler = onFinish else { return }
        onFinish = nil
        let text = currentEditor()?.string ?? stringValue
        delegate = nil
        abortEditing()
        backdrop.removeFromSuperview()
        removeFromSuperview()
        handler(save && text != item.label ? text : nil)
    }

    func controlTextDidEndEditing(_ notification: Notification) { finish(save: true) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        switch command {
        case #selector(NSResponder.cancelOperation(_:)): finish(save: false)
        case #selector(NSResponder.insertNewline(_:)): finish(save: true)
        default: return false
        }
        return true
    }
}
