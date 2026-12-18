import SwiftUI

enum RecorderCountdown {
    static let preference = "recorder.countdown.enabled"

    static let duration = "recorder.countdown.duration"
    static let openEditor = "recorder.after-take.edit"

    /// The old Boolean remains authoritative for existing preferences.
    static func delay(_ defaults: UserDefaults = .standard) -> Int {
        defaults.bool(forKey: preference) ? (defaults.integer(forKey: duration) == 5 ? 5 : 3) : 0
    }

    /// Skipping wakes only the current sleep. Cancelling the preparation
    /// still throws, before a project or a writer can be created.
    @MainActor final class Skip {
        fileprivate var waiting: Task<Void, Error>?
        fileprivate var requested = false
        func request() {
            requested = true
            waiting?.cancel()
        }
    }

    @MainActor static func run(seconds: Int = 3, skip: Skip? = nil, tick: (Int) throws -> Void) async throws {
        try Task.checkCancellation()
        guard seconds > 0 else { return }
        let start = ContinuousClock.now
        for number in (1...seconds).reversed() {
            try Task.checkCancellation()
            if skip?.requested == true { break }
            try tick(number)
            if skip?.requested == true { break }
            let deadline = start.advanced(by: .seconds(seconds + 1 - number))
            let delay = Task { try await Task.sleep(until: deadline, clock: .continuous) }
            skip?.waiting = delay
            defer { skip?.waiting = nil }
            try await withTaskCancellationHandler {
                do { try await delay.value }
                catch { if skip?.requested != true { throw error } }
            } onCancel: { delay.cancel() }
        }
        try Task.checkCancellation()
    }
}

struct CountdownChoice: View {
    var optionMinWidth: CGFloat = 52
    @AppStorage(RecorderCountdown.preference) private var enabled = false
    @AppStorage(RecorderCountdown.duration) private var seconds = 3

    var body: some View {
        AppSegmentedChoice(options: [0, 3, 5], selection: Binding(
            get: { enabled ? (seconds == 5 ? 5 : 3) : 0 },
            set: { value in
                if value > 0 { seconds = value }
                enabled = value > 0
            }
        ), label: { $0 == 0 ? appLocalized("开关状态 · 关闭") : String(format: appLocalized("%lld 秒"), Int64($0)) },
        optionMinWidth: optionMinWidth)
        .fixedSize()
        .accessibilityLabel(appLocalized("倒计时"))
    }
}

struct RecorderLeadInBar: View {
    let seconds: Int
    let cancel: () -> Void
    let skip: () -> Void
    var embedded = false
    var body: some View {
        RecorderBarRow(height: 48) {
            Button(action: cancel) {
                AppLineIcon(kind: .close, size: 14)
                    .frame(width: 30, height: 30)
                    .background(EditorTheme.chrome(0.08), in: Circle())
            }
            .buttonStyle(RecorderPlainPressButtonStyle())
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel(appLocalized("取消倒计时"))
            .help(appLocalized("取消倒计时"))
            .padding(.leading, 10)
            VStack(alignment: .leading, spacing: 2) {
                Text(appLocalized("即将开始")).font(.appUI(size: 13, weight: .semibold))
                Text(appLocalized("回车跳过倒计时")).font(.appUI(size: 11))
                    .foregroundStyle(EditorTheme.secondaryText)
            }
            .fixedSize().padding(.leading, 12).frame(minWidth: 122, alignment: .leading)
        } trailing: {
            Button(action: skip) {
                RecorderCountdownDial(seconds: seconds)
                    .frame(width: 36, height: 36)
                    .background(EditorTheme.recording, in: RecorderTakePlate(ready: false))
            }
            .buttonStyle(RecorderPlainPressButtonStyle())
            .help(appLocalized("跳过倒计时"))
            .accessibilityHint(appLocalized("跳过倒计时"))
            .keyboardShortcut(.defaultAction)
            if !embedded { RecorderDragGrip().padding(.trailing, 4) }
        }
        .foregroundStyle(EditorTheme.primaryText)
        .accessibilityIdentifier(RecorderAccessibilityID.phasePreparing)
    }
}

struct RecorderCountdownDial: View {
    let seconds: Int
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var drained = false
    @State private var initial = 3

    var body: some View {
        ZStack {
            Circle().strokeBorder(EditorTheme.onAccentFill.opacity(0.24), lineWidth: 2)
            Circle().trim(from: 0, to: reduced ? CGFloat(seconds) / CGFloat(max(initial, seconds)) : drained ? 0 : 1)
                .stroke(EditorTheme.onAccentFill, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(1)
            Text(String(seconds))
                .font(.system(size: 15, weight: .bold, design: .rounded)).monospacedDigit()
                .contentTransition(reduced ? .identity : .numericText(countsDown: true))
                .animation(reduced ? nil : RecorderMotion.settle, value: seconds)
        }
        .frame(width: 28, height: 28)
        .foregroundStyle(EditorTheme.onAccentFill)
        .onAppear {
            initial = seconds
            if !reduced { withAnimation(.linear(duration: Double(seconds))) { drained = true } }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(format: appLocalized("%lld 秒后开始录制"), Int64(seconds)))
    }
}
