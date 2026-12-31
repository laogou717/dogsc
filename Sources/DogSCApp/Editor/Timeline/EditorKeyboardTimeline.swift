import AppKit
import RecorderCore
import SwiftUI

extension EditorTimelineView {
    var keyboardRowAvailable: Bool {
        mediaSession.mediaPlan?.pointer.hasKeyboardActivity(edits: editorStore.project.timeline.keyboardEdits) == true
    }

    var showsKeyboardRow: Bool { editorStore.showsKeyboardTrack && keyboardRowAvailable }

    var keyboardRowClips: [KeyboardHintClip] {
        guard let pointer = mediaSession.mediaPlan?.pointer else { return [] }
        return pointer.keyboardClips(edits: editorStore.project.timeline.keyboardEdits)
    }

    var selectedKeyboardClip: KeyboardHintClip? {
        guard let id = editorStore.selectedKeyboardID, showsKeyboardRow else { return nil }
        return keyboardRowClips.first { $0.id == id }
    }

    func keyboardTimeline(width: CGFloat, duration: Double) -> some View {
        let visible = EditorTimelineViewportPresentation.bufferedTimeRange(
            documentWidth: width, duration: duration, visibleRange: clampedTimelineVisibleDocumentRange(width: width))
        return EditorKeyboardTimeline(owner: self, clips: keyboardRowClips, visible: visible, width: width,
                                      duration: duration, height: keyboardRowHeight)
            .disabled(isCameraSyncEditing || editorStore.selection == .crop)
    }

    func selectKeyboardClip(_ clip: KeyboardHintClip, seek: Bool = true) {
        if editorStore.selectedKeyboardID != clip.id {
            clearTimelineSelection()
            editorStore.selection = .keyboard(clip.id)
        }
        editorStore.claimTimelineKeyboardFocus()
        if seek {
            let inside = playbackTime >= clip.startTime && playbackTime < clip.endTime
            seekToEditPoint(inside ? playbackTime : clip.startTime + min(0.39, clip.duration * 0.58))
        }
    }

    func applyKeyboardAction(_ action: EditorStore.KeyAction, to clip: KeyboardHintClip) {
        do {
            try editorStore.editKeyboardClip(clip, action: action)
        } catch { onError(appErrorDescription(error)) }
    }

    enum KeyboardTimingAction { case trimStart, trimEnd, split }

    func editSelectedKeyboardTiming(_ action: KeyboardTimingAction) {
        guard let clip = selectedKeyboardClip else { return }
        editKeyboardTiming(clip, action, at: effectiveTimelineEditTime)
    }

    func editKeyboardTiming(_ clip: KeyboardHintClip, _ action: KeyboardTimingAction, at time: Double) {
        guard gestureOwnership.activeIntent == nil, time > clip.startTime, time < clip.endTime else { return }
        var timeline = editorStore.project.timeline
        guard let id = timeline.adjustKeyboardClip(clip,
            start: action == .trimStart ? time : clip.startTime,
            end: action == .trimEnd ? time : clip.endTime,
            splitAt: action == .split ? time : nil) else { return }
        do {
            try editorStore.replaceTimeline(with: timeline, actionName: action == .split ? "分割按键提示" : "修剪按键提示")
            editorStore.selection = .keyboard(id)
            seekToEditPoint(time)
        } catch { onError(appErrorDescription(error)) }
    }

    /// Keep the committed ID and row alive for the whole drag. Only the
    /// preview sees the new time range until mouse-up creates one undo step.
    func dragKeyboardEdge(_ clip: KeyboardHintClip, leading: Bool, delta: Double, ended: Bool,
                          width: CGFloat, duration: Double) {
        let intent = EditorTimelineGestureIntent.keyboardTrim(clip.id, leading: leading)
        if gestureOwnership.activeIntent == nil {
            guard !ended, keyboardRowClips.contains(where: { $0.id == clip.id }) else { return }
            selectKeyboardClip(clip, seek: false)
            guard beginTimelineGesture(intent) else { return }
            editorStore.beginInteraction(tool: .select, selection: .keyboard(clip.id))
            timelineInteractionID = editorStore.interaction?.id
        }
        guard gestureOwnership.activeIntent == intent else { return }
        guard let owned = timelineInteractionID, owned == editorStore.interaction?.id else {
            interactionMotion.surface?.cancel()
            endTimelineGesture(intent)
            return
        }
        let origin = leading ? clip.startTime : clip.endTime
        let minimum = min(KeyboardHintClip.minimumDuration, clip.duration)
        let lower = leading ? clip.limits.lowerBound : min(clip.endTime, clip.startTime + minimum)
        let upper = leading ? max(clip.startTime, clip.endTime - minimum) : clip.limits.upperBound
        let snapped = magneticTime(origin + delta, width: width, duration: duration,
                                   initial: [origin], legalTargets: lower...upper)
        let time = timelineSnap.targetTime ?? (abs(delta) < timelineFrameDuration * 0.5 ? origin
            : snappedEditableTime(snapped, lowerBound: lower, upperBound: upper))
        let start = leading ? time : clip.startTime
        let end = leading ? clip.endTime : time
        let range = start...end
        if !ended, gestureOwnership.keyboardTrim == range { return }
        var timeline = editorStore.project.timeline
        let target = timeline.adjustKeyboardClip(clip, start: start, end: end)
        gestureOwnership.keyboardTrim = range
        editorStore.updateTimelineInteraction { $0.timeline.keyboardEdits = timeline.keyboardEdits }
        seekToEditPoint(time)
        guard ended else {
            let scale = width / max(0.001, duration)
            let frame = CGRect(x: clip.startTime * scale, y: timelineScaleHeight + 3,
                               width: clip.duration * scale, height: keyboardRowHeight - 6)
            _ = interactionMotion.surface?.present(id: owned, frame: frame, hue: .primary,
                mode: leading ? .leading : .trailing, start: start * scale, end: end * scale,
                scale: scale, yOffset: 0, cursor: time * scale, caption: "")
            return
        }
        defer {
            interactionMotion.surface?.cancel()
            endTimelineGesture(intent)
        }
        do {
            if let target, try editorStore.commitInteraction(actionName: "修剪按键提示") {
                editorStore.selection = .keyboard(target)
            } else {
                editorStore.cancelInteraction()
            }
        } catch {
            editorStore.cancelInteraction()
            onError(appErrorDescription(error))
        }
    }
}


extension EditorStore {
    enum KeyAction {
        case visibility, mute, remove

        func title(for edit: KeyboardHintEdit) -> String {
            switch self {
            case .visibility: edit.hidden ? "显示这处提示" : "隐藏这处提示"
            case .mute: edit.muted ? "恢复这处按键声" : "静音这处按键声"
            case .remove: "移除此处按键"
            }
        }
    }

    func editKeyboardClip(_ clip: KeyboardHintClip, action: KeyAction) throws {
        var timeline = project.timeline
        guard action != .mute || clip.activity == .typing,
              var edit = timeline.keyboardEdit(for: clip), !edit.removed else { return }
        let title = action.title(for: edit)
        switch action {
        case .visibility: edit.hidden.toggle()
        case .mute: edit.muted.toggle()
        case .remove: edit.removed = true
        }
        timeline.setKeyboardEdit(edit, for: clip)
        try replaceTimeline(with: timeline, actionName: title)
        if action == .remove, selectedKeyboardID == clip.id { selection = nil }
    }
}

/// Click selects a normal timeline target. Only an explicit double click
/// opens the navigation popover, so it never steals the next edit shortcut.
struct EditorKeyboardTimeline: View {
    let owner: EditorTimelineView
    let clips: [KeyboardHintClip]
    let visible: ClosedRange<Double>
    let width: CGFloat
    let duration: Double
    let height: CGFloat
    @State private var showsActions = false
    @State private var hovered: KeyboardHintClip.ID?

    private var selection: KeyboardHintClip.ID? { owner.editorStore.selectedKeyboardID }
    private var pointsPerSecond: CGFloat { width / max(duration, 0.001) }
    private var selectedIndex: Int? {
        guard let selection else { return nil }
        return clips.firstIndex { $0.id == selection }
    }

    var body: some View {
        let index = selectedIndex
        let visibleIndices = EditorTimelineViewportPresentation.visibleIntervalIndices(
            in: clips, timeRange: visible, startTime: { $0.startTime }, endTime: { $0.endTime },
            retainingIndices: index.map { [$0] } ?? [])
        return ZStack(alignment: .leading) {
            Color.clear.contentShape(Rectangle()).onTapGesture { owner.clearTimelineSelection() }
            ForEach(visibleIndices, id: \.self) { i in
                clipButton(clips[i])
            }
            if clips.isEmpty {
                Text(appLocalized("按键已移除，可撤销"))
                    .font(EditorTypography.helper)
                    .foregroundStyle(EditorTheme.secondaryText)
                    .padding(.leading, 6)
            }
        }
        .frame(width: width, height: height)
        .overlay(alignment: .leading) {
            let anchor = index.map { clips[$0].startTime * pointsPerSecond } ?? 0
            Color.clear.frame(width: 2, height: height - 4)
                .editorPopover(isPresented: $showsActions, arrowEdge: .bottom) {
                    if let index { actions(for: index) }
                }
                .offset(x: max(0, min(width - 2, anchor + 4)))
                .allowsHitTesting(false)
        }
        .onChange(of: selectedIndex) { _, new in
            if new == nil { showsActions = false }
        }
    }

    private func clipButton(_ clip: KeyboardHintClip) -> some View {
        let selected = selection == clip.id
        let draft = selected ? owner.gestureOwnership.keyboardTrim : nil
        let start = draft?.lowerBound ?? clip.startTime
        let end = draft?.upperBound ?? clip.endTime
        let length = (end - start) * pointsPerSecond
        let size = max(2, length - min(3, length * 0.12))
        let outside = size < TimelineTrimGrip.minimumInsideWidth
        let active = selected || hovered == clip.id
        let text = clip.activity.shortcut ?? appLocalized("正在输入")
        let inset = min(active && !outside ? 10 : 7, size * 0.22)
        return clipLabel(clip, text: text, size: size - 2 * inset)
            .font(.appUI(size: 11.5, weight: .medium))
            .padding(.horizontal, inset)
            .frame(width: size, height: height - 6, alignment: .leading)
            .foregroundStyle(selected ? EditorTheme.onAccentFill : EditorTheme.primaryText)
            .background(selected ? EditorTheme.accent : EditorTheme.chrome(size < 21 ? 0.22 : 0.065),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .opacity(clip.edit.hidden && !selected ? 0.58 : 1)
            .clipped().contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { point in
                if owner.timelinePressModifiers.contains(.option) {
                    owner.selectKeyboardClip(clip, seek: false)
                    let raw = start + point.x / pointsPerSecond
                    let aligned = owner.optionCutAnchor(x: raw * pointsPerSecond,
                        width: owner.timelineDuration * pointsPerSecond, duration: owner.timelineDuration)
                    owner.editKeyboardTiming(clip, .split, at: aligned ?? owner.snappedTimelineTime(raw))
                } else {
                    owner.selectKeyboardClip(clip, seek: !selected)
                    if selected { owner.seekTimeline(to: start + point.x / pointsPerSecond) }
                }
            }
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                guard !owner.timelinePressModifiers.contains(.option) else { return }
                owner.selectKeyboardClip(clip)
                showsActions = true
            })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text + " · " + EditorView.transportTimestamp(start))
            .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
            .accessibilityAction { owner.selectKeyboardClip(clip) }
            .help(text + " · " + appLocalized("拖动两端修剪，双击管理按键"))
            .contextMenu {
                Button(appLocalized("管理按键")) { owner.selectKeyboardClip(clip); showsActions = true }
                Divider()
                Button(appLocalized(EditorStore.KeyAction.visibility.title(for: clip.edit))) { apply(.visibility, to: clip) }
                if clip.activity == .typing {
                    Button(appLocalized(EditorStore.KeyAction.mute.title(for: clip.edit))) { apply(.mute, to: clip) }
                }
                Button(appLocalized(EditorStore.KeyAction.remove.title(for: clip.edit))) { apply(.remove, to: clip) }
                owner.previewMenu(times: [clip.startTime..<clip.endTime])
            }
            .overlay(alignment: .leading) {
                grip(clip, leading: true, outside: outside, selected: selected, active: active)
            }
            .overlay(alignment: .trailing) {
                grip(clip, leading: false, outside: outside, selected: selected, active: active)
            }
            .onHover { inside in
                if inside { hovered = clip.id }
                else if hovered == clip.id { hovered = nil }
            }
            .offset(x: start * pointsPerSecond)
            .zIndex(selected ? 2 : (active ? 1 : 0))
    }

    private func grip(_ clip: KeyboardHintClip, leading: Bool, outside: Bool,
                      selected: Bool, active: Bool) -> some View {
        let side = TimelineTrimGrip.outsideWidth
        let body = height - 6
        let tint = selected || outside ? EditorTheme.onAccentFill : EditorTheme.secondaryText
        return Capsule().fill(tint)
            .frame(width: TimelineTrimGrip.lineWidth, height: TimelineTrimGrip.markHeight(body))
            .frame(width: outside ? side : 9, height: outside ? TimelineTrimGrip.outsideHeight(body) : body)
            .background { if outside { Capsule().fill(EditorTheme.accent) } }
            .opacity(active ? 1 : 0)
            .contentShape(Rectangle())
            .editorCursor(.resizeLeftRight)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(editorTimelineDocumentCoordinateSpace))
                .onChanged { value in
                    owner.dragKeyboardEdge(clip, leading: leading, delta: value.translation.width / pointsPerSecond,
                                           ended: false, width: width, duration: duration)
                }
                .onEnded { value in
                    owner.dragKeyboardEdge(clip, leading: leading, delta: value.translation.width / pointsPerSecond,
                                           ended: true, width: width, duration: duration)
                })
            .onTapGesture { owner.selectKeyboardClip(clip) }
            .offset(x: outside ? (leading ? -side : side) : 0)
            .allowsHitTesting(!outside || active)
    }


    private func clipLabel(_ clip: KeyboardHintClip, text: String, size: CGFloat) -> some View {
        // Reserve space for status icons first. At low timeline zoom the
        // final key alone is more legible than an ellipsis after ⌘.
        let typing = clip.activity == .typing
        let showEye = clip.edit.hidden
        let showSound = typing && clip.edit.muted && size >= 42
        let available = size - (showEye || typing ? 18 : 0) - (showSound ? 16 : 0)
        return HStack(spacing: 4) {
            if size >= 12 {
                if showEye {
                    TimelineGlyph(kind: .eyeOff, size: min(13, size * 0.72))
                } else if typing {
                    TimelineGlyph(kind: .keyboard, size: min(14, size * 0.72))
                }
                if showSound { TimelineGlyph(kind: .mute, size: min(12, size * 0.72)) }
                if available >= (typing ? 50 : 12) {
                    let short = available < 24 ? String(text.suffix(1)) : text.replacingOccurrences(of: " ", with: "")
                    Text(verbatim: available < 46 ? short : text).lineLimit(1).minimumScaleFactor(0.72)
                }
            }
        }
    }

    private func actions(for index: Int) -> some View {
        let clip = clips[index]
        return KeyboardHintClipActions(clip: clip, navigation: .init(index: index, count: clips.count) {
            if clips.indices.contains($0) { owner.selectKeyboardClip(clips[$0]) }
        }) { apply($0, to: clip) }
        .fixedSize().padding(6)
    }

    private func apply(_ action: EditorStore.KeyAction, to clip: KeyboardHintClip) {
        if action == .remove { showsActions = false }
        owner.applyKeyboardAction(action, to: clip)
    }
}

/// The inspector and the lane edit the same occurrence. Only the lane's
/// popover needs arrows for jumping to a different occurrence.
struct KeyboardHintClipActions: View {
    struct Navigation {
        let index: Int
        let count: Int
        let select: (Int) -> Void
    }
    let clip: KeyboardHintClip
    var navigation: Navigation? = nil
    let apply: (EditorStore.KeyAction) -> Void

    var body: some View {
        HStack(spacing: 3) {
            if let navigation {
                icon(.left, title: "上一处按键") {
                    navigation.select(navigation.index - 1)
                }.disabled(navigation.index == 0)
            }
            Text(verbatim: clip.activity.shortcut ?? appLocalized("正在输入"))
                .font(.appUI(size: 12, weight: .semibold))
                .foregroundStyle(EditorTheme.primaryText)
                .lineLimit(1)
            Text(verbatim: EditorView.transportTimestamp(clip.startTime))
                .font(.appUI(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(EditorTheme.secondaryText)
                .fixedSize()
                .padding(.leading, 3)
            if let navigation {
                icon(.right, title: "下一处按键") {
                    navigation.select(navigation.index + 1)
                }.disabled(navigation.index + 1 == navigation.count)
                Divider().frame(height: 15).padding(.horizontal, 3)
            } else {
                Spacer(minLength: 0)
            }
            icon(clip.edit.hidden ? .eyeOff : .eye, title: EditorStore.KeyAction.visibility.title(for: clip.edit)) {
                apply(.visibility)
            }
            .accessibilityIdentifier("editor.keyboard.clip.visibility")
            if clip.activity == .typing {
                icon(clip.edit.muted ? .mute : .sound, title: EditorStore.KeyAction.mute.title(for: clip.edit)) {
                    apply(.mute)
                }
                .accessibilityIdentifier("editor.keyboard.clip.mute")
            }
            icon(.trash, title: "移除此处按键") { apply(.remove) }
                .accessibilityIdentifier("editor.keyboard.clip.remove")
        }
    }

    private func icon(_ glyph: TimelineGlyph.Kind, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            TimelineGlyph(kind: glyph, size: 15)
                .frame(width: 26, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(.editorToolbarPress)
        .foregroundStyle(glyph == .trash ? EditorTheme.focus : EditorTheme.bodyText)
        .accessibilityLabel(appLocalized(title)).help(appLocalized(title))
    }
}
