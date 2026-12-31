import SwiftUI

struct EditorPromptField: View {
    let title: String
    @Binding var text: String
    var axis: Axis = .horizontal
    @Environment(\.colorScheme) private var scheme
    @FocusState private var editing: Bool
    @State private var composing = false

    var body: some View {
        TextField(scheme == .dark ? "" : title, text: $text, axis: axis)
            .textFieldStyle(.plain)
            .focused($editing)
            .accessibilityLabel(Text(verbatim: title))
            .onChange(of: editing) { if !editing { composing = false } }
            .onReceive(NotificationCenter.default.publisher(for: NSText.didChangeNotification)) { note in
                guard editing, let editor = note.object as? NSTextView,
                      editor.window?.firstResponder === editor else { return }
                composing = editor.hasMarkedText()
            }
            .background(alignment: axis == .vertical ? .topLeading : .leading) {
                if scheme == .dark && text.isEmpty && !composing {
                    Text(verbatim: title)
                        .foregroundStyle(EditorTheme.tertiaryText)
                        .lineLimit(axis == .vertical ? 2 : 1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

struct EditorSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let resetValue: Double
    var keyboardStep: Double? = nil
    var title: String? = nil
    var formatValue: ((Double) -> String)? = nil
    var showsFloatingValue = true
    var scale: EditorSliderScale = .linear
    var livePosition: EditorSliderPosition? = nil
    var onEditingChanged: (Bool) -> Void = { _ in }

    @Environment(\.isEnabled) private var isEnabled
    @State private var isDragging = false
    @State private var dragStartValue: Double?
    @State private var previousClick: Click?
    @State private var pendingReset = false
    @State private var moved = false

    private struct Click {
        let point: CGPoint
        let time: Date
        let id = UUID()

        func precedes(_ drag: DragGesture.Value) -> Bool {
            let interval = drag.time.timeIntervalSince(time)
            return interval >= 0 && interval <= NSEvent.doubleClickInterval &&
                hypot(drag.startLocation.x - point.x, drag.startLocation.y - point.y) <= 4
        }
    }

    @State private var isFocused = false
    @State private var isHovered = false

    private var fraction: Double { scale.fraction(value, in: range) }

    var body: some View {
        HStack(spacing: 14) {
            if let title {
                Text(appLocalized(title)).font(.appUI(size: 13)).foregroundStyle(EditorTheme.chrome(0.8))
                    .frame(width: 90, alignment: .leading).lineLimit(2)
            }
            GeometryReader { proxy in
                let width = max(proxy.size.width, 20)
                let inset: CGFloat = 7
                let travel = max(width - inset * 2, 1)
                let center = inset + fraction * travel
                let engaged = isDragging || (isHovered && isEnabled)
                ZStack(alignment: .leading) {
                    if let livePosition {
                        EditorLiveSliderTrack(position: livePosition, engaged: isFocused || engaged, dragging: isDragging)
                            .allowsHitTesting(false)
                    } else {
                        Capsule().fill(EditorTheme.sliderRail).frame(height: 3)
                        Capsule().fill(EditorTheme.sliderInk)
                            .frame(width: max(center, 3), height: 3)
                        Circle().fill(EditorTheme.sliderThumb)
                            .overlay { Circle().strokeBorder(EditorTheme.chrome(isFocused || engaged ? 0.28 : 0.12), lineWidth: 0.5) }
                            .shadow(color: .black.opacity(0.18), radius: 1.5, y: 1)
                            .frame(width: 14, height: 14)
                            .scaleEffect(isDragging ? 1.12 : 1)
                            .offset(x: center - 7)
                    }
                }
                .frame(height: 28)
                .animation(SpringMotion.micro, value: engaged)
                .contentShape(Rectangle())
                .onHover { isHovered = $0 }
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        guard isEnabled else { return }
                        if !isDragging {
                            isDragging = true
                            moved = false
                            pendingReset = previousClick?.precedes(drag) == true
                            if abs(drag.startLocation.x - (inset + fraction * travel)) <= 12 { dragStartValue = value }
                            onEditingChanged(true)
                        }
                        if hypot(drag.translation.width, drag.translation.height) > 3 { moved = true }
                        if !moved && (pendingReset || (dragStartValue != nil && drag.translation.width == 0)) { return }
                        submitDrag(drag, inset: inset, travel: travel)
                    }
                    .onEnded { drag in
                        guard isDragging else { return }
                        let isClick = !moved && hypot(drag.translation.width, drag.translation.height) <= 3
                        let reset = isClick && pendingReset
                        let click = reset ? previousClick : (isClick ? Click(point: drag.location, time: drag.time) : nil)
                        previousClick = reset ? nil : click
                        if isEnabled && !reset { submitDrag(drag, inset: inset, travel: travel) }
                        EditorDragFrameCoalescer.shared.flush()
                        if isEnabled && reset { applyDefault() }
                        isDragging = false
                        dragStartValue = nil
                        EditorSlider.$clickID.withValue(click?.id) { onEditingChanged(false) }
                    })
            }.frame(height: 28)
        }
        .opacity(isEnabled ? 1 : 0.4)
        .background {
            EditorSliderKeyboardBridge(requestsFocus: isDragging, isEnabled: isEnabled,
                onFocusChange: { isFocused = $0 }, onStep: { direction, coarse in adjust(direction, coarse: coarse) })
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        .appKeyboardFocusScrollTarget(isFocused: isFocused)
        .accessibilityElement()
        .accessibilityValue(formatValue?(value) ?? String(format: "%.0f", value))
        .accessibilityAdjustableAction { direction in
            guard isEnabled else { return }
            switch direction { case .increment: adjust(1); case .decrement: adjust(-1); @unknown default: break }
        }
        .accessibilityAction(named: Text(appLocalized("恢复默认值"))) {
            guard isEnabled && !isDragging else { return }
            onEditingChanged(true)
            applyDefault()
            onEditingChanged(false)
        }
        .help(appLocalized("双击恢复默认值"))
        .onDisappear {
            previousClick = nil
            if isDragging { isDragging = false; dragStartValue = nil; onEditingChanged(false) }
        }
    }

    private func submitDrag(_ drag: DragGesture.Value, inset: CGFloat, travel: CGFloat) {
        let proposed: Double
        if let dragStartValue {
            proposed = scale.fraction(dragStartValue, in: range) + Double(drag.translation.width / travel)
        } else {
            proposed = Double((drag.location.x - inset) / travel)
        }
        let next = scale.value(proposed, in: range)
        let span = max(range.upperBound - range.lowerBound, 1e-6)
        let tolerance = span * (livePosition == nil ? 1e-5 : 1e-10)
        EditorDragFrameCoalescer.shared.submit {
            let current = livePosition.map { scale.value($0.fraction, in: range) } ?? value
            if abs(next - current) > tolerance { value = next }
        }
    }

    @TaskLocal static var clickID: UUID?

    private func applyDefault() {
        value = min(range.upperBound, max(range.lowerBound, resetValue))
    }

    private func adjust(_ direction: Double, coarse: Bool = false) {
        let step = 1.0 / (coarse ? 10 : 100)
        onEditingChanged(true)
        if let keyboardStep {
            value = min(range.upperBound, max(range.lowerBound, value + direction * keyboardStep))
        } else {
            value = scale.value(fraction + direction * step, in: range)
        }
        onEditingChanged(false)
    }

}

struct EditorInspectorParameterEditConfiguration {
    let draftText: String
    let onBegin: () -> Void
    let onPreview: (String) -> Bool
    let onCommit: () -> Void
    let onCancel: () -> Void
}

struct EditorInspectorParameterReadout: View {
    @Environment(\.isEnabled) private var isEnabled

    let title: String
    let valueText: String
    var accessibilityTitle: String? = nil
    var isEditing = false
    var editConfiguration: EditorInspectorParameterEditConfiguration? = nil
    var showsTitle = true
    var isEmbedded = false
    var compact = false
    var centered = false

    @State private var isValueHovered = false
    @State private var isTextEditing = false
    @State private var draftText = ""
    @State private var draftIsValid = true
    @State private var validationFailed = false
    @FocusState private var valueFieldFocused: Bool

    var body: some View {
        let isActive = isEditing || isTextEditing

        let readout = HStack(spacing: compact ? 6 : 10) {
            if showsTitle {
                Text(appLocalized(title))
                    .font(EditorTypography.controlLabel)
                    .foregroundStyle(
                        EditorTheme.chrome(
                            isEnabled ? (isActive ? 0.94 : 0.72) : 0.34
                        )
                    )
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)

                if !compact { Spacer(minLength: 8) }
            }

            if let editConfiguration {
                editableValue(editConfiguration, isActive: isActive)
            } else {
                valueLabel(isActive: isActive)
            }
        }

        return Group {
            if editConfiguration == nil {
                readout.accessibilityHidden(true)
            } else {
                readout
            }
        }
        .animation(SpringMotion.snappy, value: isActive)
        .onDisappear {
            guard isTextEditing, let editConfiguration else { return }
            cancelTextEditing(editConfiguration)
        }
    }

    private var localizedInputTitle: String {
        appLocalized(accessibilityTitle ?? title)
    }

    private func valueLabel(isActive: Bool, showsValue: Bool = true) -> some View {
        Text(valueText)
            .font(.appUI(size: 12.5, design: .monospaced))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .foregroundStyle(EditorTheme.primaryText.opacity(isEnabled ? 1 : 0.4))
            .opacity(showsValue ? 1 : 0)
            .padding(.horizontal, 7)
            .frame(minWidth: 44, minHeight: 26, maxHeight: 26, alignment: centered ? .center : .trailing)
            .background(valueBackground(isActive: isActive))
    }

    @ViewBuilder
    private func editableValue(
        _ configuration: EditorInspectorParameterEditConfiguration,
        isActive: Bool
    ) -> some View {
        if isTextEditing {
            valueLabel(isActive: true, showsValue: false)
                .overlay {
                    TextField("", text: $draftText)
                        .textFieldStyle(.plain)
                        .tint(nil)
                        .font(EditorTypography.controlValue).monospacedDigit()
                        .foregroundStyle(
                            validationFailed
                                ? EditorTheme.destructiveText.opacity(0.92)
                                : EditorTheme.primaryText
                        )
                        .multilineTextAlignment(centered ? .center : .trailing)
                        .padding(.horizontal, 7)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .focused($valueFieldFocused)
                        .appKeyboardFocusScrollTarget(isFocused: valueFieldFocused)
                        .onSubmit { commitTextEditing(configuration) }
                        .onExitCommand { cancelTextEditing(configuration) }
                        .onChange(of: draftText) { _, newValue in
                            draftIsValid = configuration.onPreview(newValue)
                            validationFailed = false
                        }
                        .onChange(of: valueFieldFocused) { _, focused in
                            guard !focused, isTextEditing else { return }
                            if draftIsValid {
                                commitTextEditing(configuration)
                            } else {
                                cancelTextEditing(configuration)
                            }
                        }
                        .accessibilityLabel(String(format: appLocalized("输入%@"), localizedInputTitle))
                        .accessibilityValue(draftText)
                }
                .overlay {
                    if validationFailed {
                        Capsule(style: .continuous)
                            .stroke(EditorTheme.destructiveText.opacity(0.58), lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                }
        } else {
            Button {
                beginTextEditing(configuration)
            } label: {
                valueLabel(isActive: isActive || isValueHovered)
            }
            .buttonStyle(.plain)
            .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .onHover { hovering in
                withAnimation(SpringMotion.hover) {
                    isValueHovered = hovering
                }
            }
            .help(String(format: appLocalized("点击输入%@"), localizedInputTitle))
            .accessibilityLabel(String(format: appLocalized("编辑%@"), localizedInputTitle))
            .accessibilityValue(valueText)
            .disabled(!isEnabled)
        }
    }

    private func valueBackground(isActive: Bool) -> some View {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(EditorTheme.chrome(isEmbedded ? 0 : isTextEditing ? 0.10 : isActive ? 0.08 : 0.045))
    }

    private func beginTextEditing(_ configuration: EditorInspectorParameterEditConfiguration) {
        draftText = configuration.draftText
        draftIsValid = true
        validationFailed = false
        isTextEditing = true
        configuration.onBegin()
        DispatchQueue.main.async {
            valueFieldFocused = true
        }
    }

    private func commitTextEditing(_ configuration: EditorInspectorParameterEditConfiguration) {
        guard isTextEditing else { return }
        guard draftIsValid else {
            validationFailed = true
            valueFieldFocused = true
            return
        }
        isTextEditing = false
        valueFieldFocused = false
        configuration.onCommit()
    }

    private func cancelTextEditing(_ configuration: EditorInspectorParameterEditConfiguration) {
        guard isTextEditing else { return }
        isTextEditing = false
        valueFieldFocused = false
        validationFailed = false
        configuration.onCancel()
    }
}

struct EditorPairedParameterValue {
    let title: String
    let accessibilityTitle: String
    let value: Double
    let range: ClosedRange<Double>
    let displayText: String
    let inputFormat: EditorSliderValueFormat
}

struct EditorPairedParameterReadouts: View {
    private enum Slot: Hashable {
        case first
        case second
    }

    let first: EditorPairedParameterValue
    let second: EditorPairedParameterValue
    let onChanged: (Double, Double) -> Void
    let onEnded: () -> Void
    let onCancelled: () -> Void
    var onEditingChanged: (Bool) -> Void = { _ in }
    var onTextPreviewValidityChanged: (Bool) -> Void = { _ in }

    var vertical = false

    @State private var activeSlot: Slot?
    @State private var hasPreview = false

    var body: some View {
        let layout = vertical ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 6)) : AnyLayout(HStackLayout(spacing: 6))
        return layout {
            field(first, slot: .first)
            field(second, slot: .second)
        }
    }

    private func field(_ parameter: EditorPairedParameterValue, slot: Slot) -> some View {
        EditorScrubField(
            title: parameter.title,
            accessibilityTitle: parameter.accessibilityTitle,
            displayText: parameter.displayText,
            editingText: parameter.inputFormat.editingText(for: parameter.value),
            value: parameter.value,
            range: parameter.range,
            isActive: activeSlot == slot,
            onBegin: { begin(slot) },
            onScrub: { value in
                hasPreview = true
                switch slot {
                case .first: onChanged(value, second.value)
                case .second: onChanged(first.value, value)
                }
            },
            onPreviewText: { preview($0, slot: slot) },
            onFinish: { finish(slot, commits: $0) }
        )
    }

    private func begin(_ slot: Slot) {
        activeSlot = slot
        hasPreview = false
        onEditingChanged(true)
    }

    private func preview(_ text: String, slot: Slot) -> Bool {
        let parameter = slot == .first ? first : second
        guard let parsed = parameter.inputFormat.value(from: text) else {
            onTextPreviewValidityChanged(false)
            return false
        }
        onTextPreviewValidityChanged(true)
        let clamped = min(max(parsed, parameter.range.lowerBound), parameter.range.upperBound)
        hasPreview = true
        switch slot {
        case .first:
            onChanged(clamped, second.value)
        case .second:
            onChanged(first.value, clamped)
        }
        return true
    }

    private func finish(_ slot: Slot, commits: Bool) {
        guard activeSlot == slot else { return }
        activeSlot = nil
        onEditingChanged(false)
        if hasPreview {
            commits ? onEnded() : onCancelled()
        }
        hasPreview = false
    }
}

struct EditorScrubField: View {
    let title: String
    let accessibilityTitle: String
    let displayText: String
    let editingText: String
    let value: Double
    let range: ClosedRange<Double>
    let isActive: Bool
    let onBegin: () -> Void
    let onScrub: (Double) -> Void
    let onPreviewText: (String) -> Bool
    let onFinish: (Bool) -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false
    @State private var cursorPushed = false
    @State private var dragStart: Double?
    @State private var typing = false
    @State private var draft = ""
    @State private var draftValid = true
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 7) {
            Text(appLocalized(title))
                .font(.appUI(size: 12, design: .monospaced))
                .foregroundStyle(EditorTheme.tertiaryText)
            Spacer(minLength: 2)
            if typing {
                TextField("", text: $draft)
                    .textFieldStyle(.plain)
                    .tint(nil)
                    .multilineTextAlignment(.trailing)
                    .font(.appUI(size: 12, design: .monospaced))
                    .foregroundStyle(draftValid ? EditorTheme.primaryText : EditorTheme.destructiveText)
                    .focused($focused)
                    .onChange(of: draft) { _, text in draftValid = onPreviewText(text) }
                    .onSubmit { endTyping(commit: draftValid) }
                    .onExitCommand { endTyping(commit: false) }
                    .onChange(of: focused) { _, isFocused in if !isFocused, typing { endTyping(commit: draftValid) } }
                    .accessibilityLabel(String(format: appLocalized("输入%@"), appLocalized(accessibilityTitle)))
            } else {
                Text(displayText)
                    .font(.appUI(size: 12, design: .monospaced))
                    .foregroundStyle(EditorTheme.secondaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .padding(.horizontal, 9)
        .frame(maxWidth: .infinity)
        .frame(height: EditorPropertyRowMetrics.height)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(EditorTheme.chrome(isActive || typing ? 0.10 : hovered ? 0.08 : 0.045))
        )
        .contentShape(Rectangle())
        .onHover { inside in
            hovered = inside
            if inside, !typing, !cursorPushed { NSCursor.resizeLeftRight.push(); cursorPushed = true }
            else if !inside, cursorPushed { NSCursor.pop(); cursorPushed = false }
        }
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { gesture in
                    guard !typing, isEnabled else { return }
                    if dragStart == nil { dragStart = value; onBegin() }
                    let fine = NSEvent.modifierFlags.contains(.shift) ? 0.1 : 1
                    let span = range.upperBound - range.lowerBound
                    let next = min(max((dragStart ?? value) + Double(gesture.translation.width) / 300 * span * fine, range.lowerBound), range.upperBound)
                    EditorDragFrameCoalescer.shared.submit {
                        onScrub(next)
                    }
                }
                .onEnded { _ in
                    guard dragStart != nil else { return }
                    EditorDragFrameCoalescer.shared.flush()
                    dragStart = nil
                    onFinish(true)
                }
        )
        .simultaneousGesture(TapGesture(count: 2).onEnded { beginTyping() })
        .accessibilityElement(children: .combine)
        .accessibilityLabel(appLocalized(accessibilityTitle))
        .accessibilityValue(displayText)
        .accessibilityAction(named: Text(appLocalized("输入"))) { beginTyping() }
        .opacity(isEnabled ? 1 : 0.45)
    }

    private func beginTyping() {
        guard isEnabled, !typing else { return }
        if cursorPushed { NSCursor.pop(); cursorPushed = false }
        draft = editingText
        draftValid = true
        typing = true
        onBegin()
        DispatchQueue.main.async { focused = true }
    }

    private func endTyping(commit: Bool) {
        guard typing else { return }
        typing = false
        focused = false
        onFinish(commit)
    }
}

struct EditorToggle: View {
    @FocusState private var hasFocus: Bool
    @Binding var isOn: Bool
    var title: String? = nil

    @ViewBuilder
    var body: some View {
        if let title {
            Button {
                withAnimation(SpringMotion.snappy) {
                    isOn.toggle()
                }
            } label: {
                Text(appLocalized(title))
                    .font(.appUI(size: 13))
                    .foregroundStyle(EditorTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: EditorPropertyRowMetrics.height)
            }
            .buttonStyle(EditorToggleButtonStyle(isOn: isOn, showsTitle: true, isFocused: hasFocus))
            .focused($hasFocus)
            .accessibilityLabel(appLocalized(title))
            .accessibilityValue(appLocalized(isOn ? "开关状态 · 开启" : "开关状态 · 关闭"))
            .accessibilityAddTraits(.isToggle)
        } else {
            Button {
                withAnimation(SpringMotion.snappy) {
                    isOn.toggle()
                }
            } label: {
                EmptyView()
            }
            .buttonStyle(EditorToggleButtonStyle(isOn: isOn, showsTitle: false, isFocused: hasFocus))
            .focused($hasFocus)
            .accessibilityAddTraits(.isToggle)
            .accessibilityValue(appLocalized(isOn ? "开关状态 · 开启" : "开关状态 · 关闭"))
        }
    }
}

private struct EditorToggleButtonStyle: ButtonStyle {
    let isOn: Bool
    let showsTitle: Bool
    let isFocused: Bool

    func makeBody(configuration: Configuration) -> some View {
        Surface(configuration: configuration, isOn: isOn, showsTitle: showsTitle, isFocused: isFocused)
    }

    private struct Surface: View {
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false
        let configuration: Configuration
        let isOn: Bool
        let showsTitle: Bool
        let isFocused: Bool

        private var isPressed: Bool { isEnabled && configuration.isPressed }
        private var showsHover: Bool { isEnabled && isHovered }

        var body: some View {
            HStack {
                if showsTitle {
                    configuration.label
                    Spacer(minLength: 8)
                }
                toggleIndicator
            }
            .contentShape(RoundedRectangle(cornerRadius: showsTitle ? 0 : 11, style: .continuous))
            .opacity(isEnabled ? 1 : 0.48)
            .onHover { isHovered = $0 }
        }

        private var toggleIndicator: some View {
            SkySwitchTrack(isOn: isOn, hovered: showsHover, pressed: isPressed, focused: isFocused)
        }
    }
}

struct SkySwitchTrack: View {
    let isOn: Bool
    let hovered: Bool
    var pressed = false
    let focused: Bool

    var body: some View {
        Capsule(style: .continuous)
            .fill(isOn ? EditorTheme.accent : EditorTheme.chrome(hovered ? 0.22 : 0.15))
            .frame(width: 31, height: 18)
            .overlay(alignment: isOn ? .trailing : .leading) {
                Capsule(style: .continuous)
                    .fill(isOn ? EditorTheme.onAccentFill : .white)
                    .shadow(color: .black.opacity(0.15), radius: 1, y: 0.5)
                    .frame(width: pressed ? 17 : 14, height: 14)
                    .padding(2)
            }
            .appKeyboardFocus(in: Capsule(), color: EditorTheme.focus, isFocused: focused)
            .animation(SpringMotion.snappy, value: isOn)
            .animation(SpringMotion.contact, value: pressed)
            .animation(SpringMotion.hover, value: hovered)
    }
}

struct EditorNumericStepEditConfiguration {
    let draftText: String
    var onBegin: () -> Void = {}
    let onPreview: (String) -> Bool
    var onCommit: () -> Void = {}
    let onCancel: (String) -> Void
}

struct EditorNumericStepControl: View {
    let title: String
    let valueText: String
    let accessibilityTitle: String
    let canDecrease: Bool
    let canIncrease: Bool
    let onDecrease: () -> Void
    let onIncrease: () -> Void
    let editConfiguration: EditorNumericStepEditConfiguration?
    let repeatsSteps: Bool
    let showsTitle: Bool

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false
    @State private var isDirectEditing = false
    @State private var directEditOriginText: String?

    init(
        _ title: String,
        valueText: String,
        accessibilityTitle: String? = nil,
        canDecrease: Bool,
        canIncrease: Bool,
        onDecrease: @escaping () -> Void,
        onIncrease: @escaping () -> Void,
        editConfiguration: EditorNumericStepEditConfiguration? = nil,
        repeatsSteps: Bool = true,
        showsTitle: Bool = true
    ) {
        self.title = title
        self.valueText = valueText
        self.accessibilityTitle = accessibilityTitle ?? title
        self.canDecrease = canDecrease
        self.canIncrease = canIncrease
        self.onDecrease = onDecrease
        self.onIncrease = onIncrease
        self.editConfiguration = editConfiguration
        self.repeatsSteps = repeatsSteps
        self.showsTitle = showsTitle
    }

    var body: some View {
        HStack(spacing: 4) {
            if showsTitle {
                Text(appLocalized(title))
                    .font(.appUI(size: 11, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.88))
                    .lineLimit(1)
            }

            Spacer(minLength: 0)

            numericValue

            HStack(spacing: 3) {
                stepButton(
                    systemImage: "minus",
                    help: String(format: appLocalized("减少%@"), appLocalized(title)),
                    isAvailable: canDecrease && !isDirectEditing,
                    action: onDecrease
                )
                stepButton(
                    systemImage: "plus",
                    help: String(format: appLocalized("增加%@"), appLocalized(title)),
                    isAvailable: canIncrease && !isDirectEditing,
                    action: onIncrease
                )
            }
        }
        .padding(.leading, 6)
        .padding(.trailing, 2)
        .frame(height: 36)
        .background(
            EditorTheme.chrome(isHovered && isEnabled ? 0.060 : 0.035),
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(
                    EditorTheme.chrome(isHovered && isEnabled ? 0.12 : 0.065),
                    lineWidth: 0.75
                )
        }
        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .opacity(isEnabled ? 1 : 0.55)
        .onHover { hovering in
            withAnimation(SpringMotion.hover) {
                isHovered = hovering
            }
        }
        .accessibilityElement(children: editConfiguration == nil ? .ignore : .contain)
        .accessibilityLabel(appLocalized(accessibilityTitle))
        .accessibilityValue(valueText)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment where canIncrease:
                onIncrease()
            case .decrement where canDecrease:
                onDecrease()
            default:
                break
            }
        }
    }

    @ViewBuilder
    private var numericValue: some View {
        if let editConfiguration {
            EditorInspectorParameterReadout(
                title: accessibilityTitle,
                valueText: valueText,
                isEditing: isDirectEditing,
                editConfiguration: EditorInspectorParameterEditConfiguration(
                    draftText: editConfiguration.draftText,
                    onBegin: {
                        directEditOriginText = editConfiguration.draftText
                        isDirectEditing = true
                        editConfiguration.onBegin()
                    },
                    onPreview: editConfiguration.onPreview,
                    onCommit: {
                        isDirectEditing = false
                        directEditOriginText = nil
                        editConfiguration.onCommit()
                    },
                    onCancel: {
                        let origin = directEditOriginText
                            ?? editConfiguration.draftText
                        isDirectEditing = false
                        directEditOriginText = nil
                        editConfiguration.onCancel(origin)
                    }
                ),
                showsTitle: false
            )
            .frame(width: 58)
        } else {
            Text(valueText)
                .font(.appUI(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color.primary.opacity(0.82))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(width: 40, alignment: .trailing)
                .padding(.horizontal, 4)
                .frame(height: 24)
                .background(
                    EditorTheme.chrome(isHovered && isEnabled ? 0.09 : 0.045),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
        }
    }

    private func stepButton(
        systemImage: String,
        help: String,
        isAvailable: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            EditorSymbol(systemImage, size: 13)
                .font(.appUI(size: 10, weight: .bold))
        }
        .buttonStyle(EditorStepButtonStyle())
        .buttonRepeatBehavior(repeatsSteps ? .enabled : .disabled)
        .disabled(!isAvailable)
        .help(help)
        .accessibilityHidden(true)
    }
}

private struct EditorStepButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> Body {
        Body(configuration: configuration)
    }

    struct Body: View {
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false
        let configuration: Configuration

        var body: some View {
            configuration.label
                .foregroundStyle(
                    isEnabled
                        ? Color.primary.opacity(isHovered ? 1 : 0.82)
                        : Color.secondary.opacity(0.45)
                )
                .frame(width: 28, height: 28)
                .background(
                    EditorTheme.chrome(
                        !isEnabled ? 0.018
                            : configuration.isPressed ? 0.14
                            : isHovered ? 0.09 : 0.045
                    ),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .appKeyboardFocus(in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .onHover { hovering in
                    withAnimation(SpringMotion.hover) {
                        isHovered = hovering
                    }
                }
        }
    }
}

struct EditorQuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> Body {
        Body(configuration: configuration)
    }

    struct Body: View {
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.editorInsideTile) private var insideTile
        @State private var isHovered = false
        let configuration: Configuration

        var body: some View {
            configuration.label
                .font(.appUI(size: 12, weight: .medium))
                .foregroundStyle(
                    isEnabled
                        ? EditorTheme.primaryText
                        : Color.secondary
                )
                .padding(.horizontal, 10)
                .frame(minHeight: EditorInterfaceHeight.compact)
                .background(
                    RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous)
                        .fill(insideTile ? EditorTheme.panelSurface : .clear)
                        .overlay(RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous).fill(
                            EditorTheme.chrome(
                                !isEnabled ? 0.02
                                    : configuration.isPressed ? EditorStateWash.pressed
                                    : isHovered ? EditorStateWash.hover : (insideTile ? 0 : 0.06)
                            )
                        ))
                        .overlay {
                            RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous)
                                .strokeBorder(EditorTheme.chrome(isHovered && isEnabled ? 0.09 : 0.05), lineWidth: 0.5)
                        }
                )
                .contentShape(RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
                .appKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
                .opacity(isEnabled ? 1 : 0.46)
                .onHover { isHovered = $0 }
                .animation(SpringMotion.hover, value: isHovered)

        }
    }
}

struct EditorPrimaryButtonStyle: ButtonStyle {
    var minHeight: CGFloat = EditorInterfaceHeight.selection

    func makeBody(configuration: Configuration) -> Body {
        Body(configuration: configuration, minHeight: minHeight)
    }

    struct Body: View {
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false
        let configuration: Configuration
        let minHeight: CGFloat

        var body: some View {
            let fill = EditorTheme.accent
            let ink = EditorTheme.onAccentFill
            configuration.label
                .font(.appUI(size: 12, weight: .semibold))
                .foregroundStyle(ink)
                .padding(.horizontal, 13)
                .frame(minHeight: minHeight)
                .background(RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous).fill(fill))
                .overlay(
                    RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous)
                        .fill(Color.black.opacity(
                            !isEnabled ? 0 : configuration.isPressed ? 0.18 : isHovered ? 0.12 : 0
                        ))
                        .allowsHitTesting(false)
                )
                .contentShape(RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
                .appKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous), color: ink.opacity(0.65))
                .opacity(isEnabled ? 1 : 0.4)
                .onHover { isHovered = $0 }
                .animation(SpringMotion.hover, value: isHovered)

        }
    }
}

struct EditorGhostButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> Body {
        Body(configuration: configuration)
    }

    struct Body: View {
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false
        let configuration: Configuration

        var body: some View {
            configuration.label
                .font(.appUI(size: 12, weight: .medium))
                .foregroundStyle(
                    isEnabled ? EditorTheme.primaryText.opacity(isHovered ? 1.0 : 0.82) : EditorTheme.tertiaryText
                )
                .padding(.horizontal, 10)
                .frame(minHeight: EditorInterfaceHeight.compact)
                .background(
                    RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous)
                        .fill(
                            EditorTheme.chrome(
                                configuration.isPressed ? 0.10
                                    : isHovered && isEnabled ? 0.055 : 0
                            )
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
                .appKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
                .opacity(isEnabled ? 1 : 0.44)
                .onHover { isHovered = $0 }
                .animation(SpringMotion.hover, value: isHovered)

        }
    }
}

struct EditorToolbarPressButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = EditorInterfaceRadius.control
    var cornerStyle: RoundedCornerStyle = .continuous
    var showsHover: Bool = true
    func makeBody(configuration: Configuration) -> Body {
        Body(configuration: configuration, cornerRadius: cornerRadius,
             cornerStyle: cornerStyle, showsHover: showsHover)
    }
    struct Body: View {
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovered = false
        let configuration: Configuration
        let cornerRadius: CGFloat
        let cornerStyle: RoundedCornerStyle
        let showsHover: Bool
        var body: some View {
            let lit = isEnabled && hovered && showsHover
            configuration.label
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: cornerStyle))
                .appKeyboardFocus(in: RoundedRectangle(cornerRadius: cornerRadius, style: cornerStyle))
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: cornerStyle)
                        .fill(EditorTheme.chrome(isEnabled ? (configuration.isPressed ? EditorStateWash.pressed : lit ? EditorStateWash.hover : 0) : 0))
                        .allowsHitTesting(false)
                }
                .opacity(isEnabled ? 1 : 0.48)
                .onHover { hovered = $0 }
                .animation(SpringMotion.micro, value: hovered)
        }
    }
}

struct EditorDismissIconButtonStyle: ButtonStyle {
    var size: CGFloat = 30

    func makeBody(configuration: Configuration) -> Body {
        Body(configuration: configuration, size: size)
    }

    struct Body: View {
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false
        let configuration: Configuration
        let size: CGFloat

        var body: some View {
            configuration.label
                .foregroundStyle(
                    isEnabled
                        ? Color.primary.opacity(isHovered ? 0.96 : 0.68)
                        : Color.secondary.opacity(0.38)
                )
                .frame(width: size, height: size)
                .background(
                    Circle()
                        .fill(
                            EditorTheme.chrome(
                                !isEnabled ? 0.02
                                    : configuration.isPressed ? 0.14
                                    : isHovered ? 0.10 : 0.05
                            )
                        )
                )
                .contentShape(Circle())
                .appKeyboardFocus(in: Circle())
                .onHover { hovering in
                    withAnimation(SpringMotion.hover) {
                        isHovered = hovering
                    }
                }
        }
    }
}

struct EditorInlineActionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> Body {
        Body(configuration: configuration)
    }

    struct Body: View {
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false
        let configuration: Configuration

        var body: some View {
            configuration.label
                .onHover { hovering in
                    withAnimation(SpringMotion.hover) {
                        isHovered = hovering
                    }
                }
        }
    }
}

struct EditorDestructiveButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> Body {
        Body(configuration: configuration)
    }

    struct Body: View {
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false
        let configuration: Configuration

        var body: some View {
            HStack(spacing: 6) {
                AppLineIcon(kind: .trash, size: 15)
                configuration.label.lineLimit(1).fixedSize()
            }
                .font(.appUI(size: 13, weight: .medium))
                .foregroundStyle(
                    EditorTheme.destructiveText.opacity(!isEnabled ? 0.4 : 1)
                )
                .padding(.horizontal, 11)
                .frame(minHeight: 30)
                .background(
                    RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous)
                        .fill(
                            EditorTheme.recording.opacity(
                                !isEnabled ? 0
                                    : configuration.isPressed ? 0.16
                                    : isHovered ? 0.10 : 0
                            )
                        )
                )
                .frame(maxWidth: .infinity, alignment: .trailing)
                .contentShape(RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
                .appKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
                .onHover { isHovered = $0 }
                .animation(SpringMotion.hover, value: isHovered)

        }
    }
}

struct EditorDestructiveIconButtonStyle: ButtonStyle {
    var size: CGFloat = 28

    func makeBody(configuration: Configuration) -> Body {
        Body(configuration: configuration, size: size)
    }

    struct Body: View {
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false
        let configuration: Configuration
        let size: CGFloat

        var body: some View {
            configuration.label
                .font(.appUI(size: 11, weight: .semibold))
                .foregroundStyle(
                    EditorTheme.destructiveText.opacity(
                        !isEnabled ? 0.32
                            : isHovered ? 0.98 : 0.76
                    )
                )
                .frame(width: size, height: size)
                .background(
                    Circle()
                        .fill(
                            EditorTheme.destructiveText.opacity(
                                configuration.isPressed ? 0.16
                                    : isHovered && isEnabled ? 0.10 : 0
                            )
                        )
                )
                .contentShape(Circle())
                .appKeyboardFocus(in: Circle())
                .onHover { hovering in
                    withAnimation(SpringMotion.hover) {
                        isHovered = hovering
                    }
                }
        }
    }
}

struct EditorThumbnailButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> Body {
        Body(configuration: configuration)
    }

    struct Body: View {
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false
        let configuration: Configuration

        var body: some View {
            configuration.label
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .appKeyboardFocus(in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .opacity(isEnabled ? 1 : 0.44)
                .onHover { hovering in
                    withAnimation(SpringMotion.hover) {
                        isHovered = hovering
                    }
                }
        }
    }
}

struct EditorSwatchButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> Body {
        Body(configuration: configuration)
    }

    struct Body: View {
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false
        let configuration: Configuration

        var body: some View {
            configuration.label
                .contentShape(Rectangle())
                .opacity(isEnabled ? 1 : 0.44)
                .onHover { hovering in
                    withAnimation(SpringMotion.hover) {
                        isHovered = hovering
                    }
                }
        }
    }
}

extension ButtonStyle where Self == EditorQuietButtonStyle {
    static var editorQuiet: EditorQuietButtonStyle { EditorQuietButtonStyle() }
}

extension ButtonStyle where Self == EditorPrimaryButtonStyle {
    static func editorPrimary(minHeight: CGFloat) -> EditorPrimaryButtonStyle {
        EditorPrimaryButtonStyle(minHeight: minHeight)
    }
}

extension ButtonStyle where Self == EditorGhostButtonStyle {
    static var editorGhost: EditorGhostButtonStyle { EditorGhostButtonStyle() }
}

extension ButtonStyle where Self == EditorToolbarPressButtonStyle {
    static var editorToolbarPress: EditorToolbarPressButtonStyle {
        EditorToolbarPressButtonStyle()
    }
}

extension ButtonStyle where Self == EditorDismissIconButtonStyle {
    static var editorDismissIcon: EditorDismissIconButtonStyle {
        EditorDismissIconButtonStyle()
    }

    static func editorDismissIcon(size: CGFloat) -> EditorDismissIconButtonStyle {
        EditorDismissIconButtonStyle(size: size)
    }
}

extension ButtonStyle where Self == EditorInlineActionButtonStyle {
    static var editorInlineAction: EditorInlineActionButtonStyle {
        EditorInlineActionButtonStyle()
    }
}

extension ButtonStyle where Self == EditorDestructiveButtonStyle {
    static var editorDestructive: EditorDestructiveButtonStyle {
        EditorDestructiveButtonStyle()
    }
}

extension ButtonStyle where Self == EditorDestructiveIconButtonStyle {
    static var editorDestructiveIcon: EditorDestructiveIconButtonStyle {
        EditorDestructiveIconButtonStyle()
    }
}

extension ButtonStyle where Self == EditorThumbnailButtonStyle {
    static var editorThumbnail: EditorThumbnailButtonStyle { EditorThumbnailButtonStyle() }
}

extension ButtonStyle where Self == EditorSwatchButtonStyle {
    static var editorSwatch: EditorSwatchButtonStyle { EditorSwatchButtonStyle() }
}

struct EditorCameraLayoutPresetButton: View {
    let title: String
    let icon: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                EditorSymbol(icon, size: 13)
                Text(appLocalized(title))
                    .font(.appUI(size: 12, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(EditorTheme.primaryText)
            .frame(maxWidth: .infinity)
            .frame(height: 28)
            .background {
                RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous)
                    .fill(EditorTheme.chrome(isHovered ? EditorStateWash.hover + 0.02 : 0.05))
            }
            .contentShape(RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
        }
        .buttonStyle(EditorToolbarPressButtonStyle(showsHover: false))
        .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
        .onHover { isHovered = $0 }
        .animation(SpringMotion.micro, value: isHovered)
    }
}

struct EditorDisclosure<Content: View>: View {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.editorInsideTile) private var insideTile
    let title: String
    let detail: String?
    let icon: String?
    let iconTint: Color?
    let accessibilityHint: String?
    private let externalExpansion: Binding<Bool>?
    @State private var localExpanded = false
    @State private var isHovered = false
    let content: Content

    init(
        _ title: String,
        detail: String? = nil,
        icon: String? = nil,
        iconTint: Color? = nil,
        expanded externalExpansion: Binding<Bool>? = nil,
        accessibilityHint: String? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.detail = detail
        self.icon = icon
        self.iconTint = iconTint
        self.externalExpansion = externalExpansion
        self.accessibilityHint = accessibilityHint
        self.content = content()
    }

    private var expansion: Binding<Bool> {
        externalExpansion ?? $localExpanded
    }

    var body: some View {
        let isExpanded = expansion.wrappedValue
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(SpringMotion.standard) {
                    expansion.wrappedValue.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    if let icon {
                        EditorSymbol(icon, size: 14)
                            .foregroundStyle(iconTint ?? EditorTheme.secondaryText)
                            .frame(width: 18, height: 18)
                    }
                    Text(appLocalized(title))
                        .font(.appUI(size: 14, weight: .medium))
                        .foregroundStyle(EditorTheme.primaryText)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if let detail {
                        Text(appLocalized(detail))
                            .font(.appUI(size: 13).monospacedDigit())
                            .foregroundStyle(EditorTheme.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    AppLineIcon(kind: .chevron, size: 12)
                        .foregroundStyle(EditorTheme.tertiaryText)
                        .frame(width: 20, height: 20)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(minHeight: 44)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(EditorTheme.chrome(!isEnabled ? 0 : isHovered ? 0.05 : 0))
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, -10)
            .onHover { isHovered = $0 }
            .animation(SpringMotion.micro, value: isHovered)
            .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.card, style: .continuous))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(appLocalized(title))
            .accessibilityValue(
                [detail.map(appLocalized), appLocalized(isExpanded ? "已展开" : "已折叠")]
                    .compactMap { $0 }
                    .joined(separator: appLocalized("，"))
            )
            .accessibilityAddTraits(.isButton)
            .accessibilityHint(accessibilityHint.map(appLocalized) ?? "")

            if isExpanded {
                VStack(alignment: .leading, spacing: 12) { content }
                    .padding(.top, 4)
                    .padding(.bottom, 8)
                    .transition(.opacity)
            }
        }
        .environment(\.editorInsideTile, true)
        .animation(SpringMotion.standard, value: isExpanded)
    }
}
