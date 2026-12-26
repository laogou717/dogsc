import SwiftUI

/// NSHostingView can report a background scene even in the key editor.
/// Use the editor and library visibility signals that own these surfaces.
/// The five bars share one phase; no display ticks reach the transcript.
struct AssistantMeter: View {
    @Environment(\.libraryPageActive) private var visible
    @Environment(\.editorIsActive) private var active
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        let paused = !visible || !active || reduce
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: paused)) { tick in
            Canvas { context, size in
                let t = paused ? 0 : tick.date.timeIntervalSinceReferenceDate
                let width = size.width / 5
                for i in 0..<5 {
                    let offset = Double(i - 2)
                    let wave = 0.5 + 0.5 * cos(6.4 * t - offset * 1.13)
                    let height = size.height * (0.23 + (0.7 - abs(offset) * 0.09) * wave)
                    let rect = CGRect(x: (Double(i) + 0.16) * width, y: (size.height - height) / 2,
                                      width: width * 0.68, height: height)
                    context.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(EditorTheme.focus))
                }
            }
        }
        .frame(width: 19, height: 18)
        .accessibilityHidden(true)
    }
}

/// This stays visible when the user is reading earlier messages or has
/// switched away from the assistant. The stop button never moves with text.
struct AssistantCompactStatus: View {
    let work: AgentTurnProgress
    let compact: Bool
    var body: some View {
        HStack(spacing: 6) {
            AssistantMeter()
            if !compact {
                TimelineView(.periodic(from: .now, by: 1)) { tick in
                    let title = work.displayTitle(at: tick.date)
                    Text(title)
                        .font(.appUI(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                        .frame(width: 118, alignment: .leading)
                }
            }
        }
        .foregroundStyle(EditorTheme.focus)
        .help(work.activity?.title ?? appLocalized("AI 剪辑"))
    }
}

struct LiveActivityRow: View {
    let work: AgentTurnProgress
    var showMark = true
    @State private var showSummary = false
    @Environment(\.accessibilityReduceMotion) private var reduce

    private var hasSummary: Bool {
        work.activity?.kind != .writing && !work.publicSummary.isEmpty
    }

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            if showMark { DogMark(size: 18) }
            VStack(alignment: .leading, spacing: 6) {
                header
                statusLine
                if let activity = work.activity, activity.kind == .writing, !activity.summary.isEmpty {
                    Text(activity.summary).lineLimit(3).truncationMode(.head)
                } else if hasSummary && showSummary {
                    Text(work.publicSummary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            .font(.appUI(size: 12))
            .foregroundStyle(EditorTheme.secondaryText)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // Keep the live range, measured progress and most recent receipt in one
    // slot. Adding and removing a line on every call also scrolls all the
    // messages above it when the reader is following the bottom.
    @ViewBuilder
    private var statusLine: some View {
        let activity = work.activity
        let detail = work.displayDetail.flatMap { $0.isEmpty ? nil : $0 }
        if work.showsStatusLine || hasSummary {
            HStack(spacing: 5) {
                if let progress = activity?.progress {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(EditorTheme.controlWell)
                            Capsule().fill(EditorTheme.focus)
                                .frame(width: proxy.size.width * progress)
                                .animation(reduce ? nil : .linear(duration: 0.18), value: progress)
                        }
                    }
                    .frame(height: 4)
                    if let units = activity?.units { Text(units).fixedSize() }
                } else if let detail {
                    AppLineIcon(kind: .clock, size: 11)
                    Text(detail).help(detail)
                } else if let result = work.lastResult {
                    AppLineIcon(kind: work.lastStepSucceeded ? .check : .warning, size: 11)
                        .foregroundStyle(work.lastStepSucceeded ? EditorTheme.success : EditorTheme.destructiveText)
                    Text(result).help(result)
                }
                if hasSummary {
                    if work.showsStatusLine { Spacer(minLength: 0) }
                    summaryButton.fixedSize()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 16)
            .monospacedDigit()
            .lineLimit(1)
            .truncationMode(.middle)
        }
    }

    /// The time beside the title belongs to the whole turn. A long gap
    /// since the last observable event has its own explicitly labelled clock.
    private var header: some View {
        TimelineView(.periodic(from: .now, by: 1)) { tick in
            let title = work.displayTitle(at: tick.date)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    AssistantMeter()
                    Text(title)
                        .font(.appUI(size: 13, weight: .semibold))
                        .foregroundStyle(EditorTheme.focus)
                        .lineLimit(1)
                        .help(title)
                    Spacer(minLength: 0)
                    if let start = work.startedAt {
                        Text(String(format: appLocalized("本轮 %@"), AgentChatModel.elapsedText(tick.date.timeIntervalSince(start))))
                            .monospacedDigit().fixedSize()
                            .foregroundStyle(EditorTheme.tertiaryText)
                    }
                }
                if let idle = work.idleTime(at: tick.date) {
                    Text(String(format: appLocalized("已有 %@ 未收到新进展"), AgentChatModel.elapsedText(idle)))
                        .monospacedDigit()
                }
            }
        }
    }

    private var summaryButton: some View {
        Button {
            withAnimation(reduce ? nil : SpringMotion.wash) { showSummary.toggle() }
        } label: {
            HStack(spacing: 5) {
                Text(appLocalized("思考摘要"))
                AppLineIcon(kind: showSummary ? .chevronUp : .chevronDown, size: 10)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
