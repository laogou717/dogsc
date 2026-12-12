import SwiftUI

enum RecorderCountdown {
    static let preference = "recorder.countdown.enabled"

    @MainActor static func run(tick: (Int) throws -> Void) async throws {
        let start = ContinuousClock.now
        for number in (1...3).reversed() {
            try Task.checkCancellation()
            try tick(number)
            try await Task.sleep(until: start.advanced(by: .seconds(4 - number)), clock: .continuous)
        }
        try Task.checkCancellation()
    }
}

/// A single fixed-width dial keeps the cancel target still between beats.
struct RecorderCountdownDial: View {
    let seconds: Int
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var drained = false

    var body: some View {
        ZStack {
            Circle().strokeBorder(RecorderStyle.recording.opacity(0.14), lineWidth: 2)
            Circle().trim(from: 0, to: reduced ? CGFloat(seconds) / 3 : drained ? 0 : 1)
                .stroke(RecorderStyle.recording, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(1)
            Text(String(seconds))
                .font(.system(size: 15, weight: .bold, design: .rounded)).monospacedDigit()
                .contentTransition(reduced ? .identity : .numericText(countsDown: true))
                .animation(reduced ? nil : RecorderMotion.settle, value: seconds)
        }
        .frame(width: 30, height: 30)
        .onAppear {
            if !reduced { withAnimation(.linear(duration: Double(seconds))) { drained = true } }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(format: appLocalized("%lld 秒后开始录制"), Int64(seconds)))
    }
}
