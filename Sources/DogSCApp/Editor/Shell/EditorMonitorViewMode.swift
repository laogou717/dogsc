import AppKit
import RecorderCore
import SwiftUI

/// Both presentation choices are temporary. Escape from a focused screening
/// goes back to exactly the viewing width the user chose before entering.
struct EditorMonitorViewMode: Equatable {
    var expanded = false
    var focused = false

    var hidesSides: Bool { expanded || focused }

    mutating func back() {
        if focused { focused = false }
        else { expanded = false }
    }
}

extension EditorView {
    var monitorFocused: Bool { editorStore.monitorMode.focused }

    func presentMonitor(_ mode: EditorMonitorViewMode) {
        guard !isCropping, !showsExportSheet, !showsShortcutCheatsheet,
              !assetMonitor.isPreviewing, editorStore.monitorMode != mode else { return }
        editorWindow?.makeFirstResponder(nil)
        if isEditingTitle { commitTitleEdit() }
        if mode.focused {
            playbackController.endHoverPreview()
            showsQuickPrompt = false
        }
        performWorkspaceReflow { editorStore.monitorMode = mode }
    }

    func toggleFocusedMonitor() {
        var mode = editorStore.monitorMode
        mode.focused.toggle()
        presentMonitor(mode)
    }

    private func toggleWideMonitor() {
        var mode = editorStore.monitorMode
        mode.expanded.toggle()
        presentMonitor(mode)
    }

    /// Leave the native title bar usable for dragging, zoom and close. The
    /// programme stays on the same display and keeps its original player.
    var screeningTitle: some View {
        ZStack {
            EditorWindowChromeInteraction().accessibilityHidden(true)
            Text(projectDisplayTitle)
                .font(.appUI(size: 12, weight: .medium))
                .lineLimit(1).truncationMode(.middle)
                .foregroundStyle(EditorTheme.secondaryText)
                .padding(.horizontal, 88)
                .allowsHitTesting(false)
        }
        .frame(height: EditorChromeMetrics.titleBarHeight)
        .background(EditorTheme.stage)
        .environment(\.colorScheme, .dark)
    }

    var monitorSizeControls: some View {
        HStack(spacing: 2) {
            let expanded = editorStore.monitorMode.expanded
            viewButton(expanded ? .narrowMonitor : .wideMonitor,
                       label: expanded ? "恢复两侧面板" : "收起两侧面板",
                       identifier: "editor.monitor.wide", active: expanded, action: toggleWideMonitor)
            viewButton(.expand, label: "专注预览（⇧⌘F）", identifier: "editor.monitor.focus", action: toggleFocusedMonitor)
        }
    }

    var leaveScreeningButton: some View {
        viewButton(.contract, label: "返回剪辑（Esc）", identifier: "editor.monitor.back", action: toggleFocusedMonitor)
    }

    private func viewButton(_ icon: AppLineIcon.Kind, label: String, identifier: String, active: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            AppLineIcon(kind: icon, size: 16)
                .frame(width: 28, height: 28)
                .foregroundStyle(active ? EditorTheme.focus : EditorTheme.bodyText)
                .background(active ? EditorTheme.selectionWash : .clear, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }
        .buttonStyle(.editorToolbarPress)
        .help(appLocalized(label))
        .accessibilityLabel(appLocalized(label))
        .accessibilityIdentifier(identifier)
    }

    func handleMonitorKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.control, .command, .shift, .option])
        let mode = editorStore.monitorMode
        if event.keyCode == 53, mode.hidesSides, !isCropping, !assetMonitor.isPreviewing,
           !showsQuickPrompt && !showsScenePresetPopover && !isEditingTitle,
           (event.window?.firstResponder as? NSTextView)?.isEditable != true {
            if !event.isARepeat {
                var prior = mode
                prior.back()
                presentMonitor(prior)
            }
            return true
        }
        guard !isCropping, !assetMonitor.isPreviewing,
              (event.window?.firstResponder as? NSTextView)?.isEditable != true else { return false }
        if event.charactersIgnoringModifiers?.lowercased() == "f", modifiers == [.command, .shift] {
            if !event.isARepeat { toggleFocusedMonitor() }
            return true
        }
        if mode.focused, modifiers.isEmpty || modifiers == [.shift] {
            switch event.keyCode {
            case 123: stepTransport(byFrames: modifiers.isEmpty ? -1 : -5)
            case 124: stepTransport(byFrames: modifiers.isEmpty ? 1 : 5)
            case 125, 126: stepToCut(forward: event.keyCode == 125)
            default: return false
            }
            return true
        }
        return false
    }

    func stepToCut(forward: Bool) {
        guard let map = try? TimelineMap(sourceSequence: editorStore.project.timeline.sourceSequence,
                                        sourceDurations: mediaSession.sourceDurations) else { return }
        let time = EditorCutNavigation.target(map, from: playbackController.latestOutputTime, forward: forward)
        playbackController.endHoverPreview()
        playbackController.seek(to: time, pausing: true)
    }
}

enum EditorCutNavigation {
    /// A cut can lie between frame-grid samples. Seek to the true boundary.
    static func target(_ map: TimelineMap, from time: TimeInterval, forward: Bool) -> TimeInterval {
        let tolerance = 1.0 / 60_000
        if forward {
            return map.segments.first { $0.outputStart > time + tolerance }?.outputStart ?? map.outputDuration
        }
        return map.segments.last { $0.outputStart < time - tolerance }?.outputStart ?? 0
    }
}

extension View {
    /// Keep controls at their full layout width while the panel is leaving.
    /// This preserves searches, scroll positions and pending field edits.
    func monitorPane(hidden: Bool, width: CGFloat) -> some View {
        frame(width: hidden ? 0 : width)
            .clipped()
            .opacity(hidden ? 0 : 1)
            .accessibilityHidden(hidden)
            .allowsHitTesting(!hidden)
            .disabled(hidden)
    }
}


/// Recording marks belong to source footage. An edit can remove a mark or
/// repeat it, so resolve against the same time map as the timeline ruler.
struct EditorMonitorMarkers: View {
    let store: EditorStore
    let media: EditorMediaSession
    @State private var cache = EditorTimelineDerivedPresentationCache()

    var body: some View {
        let markers = store.project.recordingMarkers
        if !markers.isEmpty,
           let map = cache.timelineMap(sourceSequence: store.project.timeline.sourceSequence,
                                       sourceDurations: media.sourceDurations) ?? media.mediaPlan?.timelineMap,
           map.outputDuration > 0 {
            let marks = cache.recordingMarkers(markers, map: map)
            EditorMonitorMarkTicks(marks: marks, duration: map.outputDuration)
                .fill(EditorTheme.bodyText)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// A single vector path keeps marker positions relative to the scrubber as
/// its width changes without redrawing a wide bitmap for a handful of ticks.
private struct EditorMonitorMarkTicks: Shape {
    let marks: [EditorRecordingMarker]
    let duration: TimeInterval

    func path(in rect: CGRect) -> Path {
        let width = max(0, rect.width - 2)
        let y = floor(rect.midY) - 3
        var last = -CGFloat.infinity
        var ticks = Path()
        for mark in marks {
            let x = rect.minX + (width * mark.outputTime / duration).rounded()
            guard x - last >= 3 else { continue }
            ticks.addRoundedRect(in: CGRect(x: x, y: y, width: 2, height: 6),
                                 cornerSize: CGSize(width: 1, height: 1))
            last = x
        }
        return ticks
    }
}
