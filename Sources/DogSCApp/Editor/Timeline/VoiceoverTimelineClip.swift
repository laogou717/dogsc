import SwiftUI

/// Only this transient cell and the transport timecode observe recording
/// ticks. No writes to the project or media cache while the take is open.
struct VoiceoverTimelineClip: View {
    let session: EditorVoiceover
    let window: TimelineLaneWindow
    let height: CGFloat
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        // When zoomed out, a long recording can span many display ticks
        // per pixel. Recompute its contour only as a new pixel is exposed.
        let scale = max(window.scale * displayScale, 0.000_001)
        let elapsed = (session.elapsed * scale).rounded() / scale
        let frame = window.frame(start: session.recordingStart, duration: elapsed, minimum: 0, height: height)
        let visible = frame.intersection(CGRect(x: 0, y: 0, width: window.width, height: height))
        if !visible.isEmpty, window.scale > 0 {
            let from = (visible.minX - frame.minX) / window.scale
            let to = (visible.maxX - frame.minX) / window.scale
            VoiceoverBand(session: session, from: from, to: to)
                .equatable()
                .frame(width: visible.width, height: height)
                .offset(x: window.origin + visible.minX)
        }
    }
}

private struct VoiceoverBand: View, Equatable {
    let session: EditorVoiceover
    let from: TimeInterval
    let to: TimeInterval

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.session === rhs.session && lhs.from == rhs.from && lhs.to == rhs.to
    }

    var body: some View {
        let duration = to - from
        let peaks = session.peaks(from: from, to: to)
        let shape = RoundedRectangle(cornerRadius: EditorTimelineClipGeometry.corner, style: .continuous)
        Canvas { context, size in
            let box = CGRect(origin: .zero, size: size)
            let area = TimelineSoundBand.waveRect(in: box)
            if size.width >= TimelineSoundBand.titleThreshold {
                let label = Text(appLocalized("旁白")).font(.appUI(size: 10.5, weight: .medium))
                    .foregroundColor(EditorTheme.focus)
                context.draw(label, at: .init(x: TimelineSoundBand.inset, y: TimelineSoundBand.labelHeight / 2),
                             anchor: .leading)
            }
            guard area.width > 0 else { return }
            // The transport may be slightly ahead of a USB packet. Leave the
            // tail empty rather than stretching speech up to the playhead.
            let fraction = min(1, Double(peaks.count) / max(duration * VoiceoverWaveform.rate, 1))
            let width = area.width * fraction
            let samples = peaks.map { TimestampedWaveformAccumulator.narrationAmplitude(Double($0)) }
            let count = min(samples.count, max(1, Int(min(2400, width.rounded(.up)))))
            let path = TimelineAudioClipWaveform.path(samples: samples[...], gain: 1, count: count,
                width: width, height: area.height, origin: area.origin)
            context.fill(Path(path), with: .color(EditorTheme.focus))
        }
        .background(EditorTheme.selectionWash)
        .clipShape(shape)
        .overlay { shape.strokeBorder(EditorTheme.focus.opacity(0.45), lineWidth: 1) }
        .padding(.horizontal, EditorTimelineClipGeometry.halfGap)
        .accessibilityLabel(appLocalized("正在录制旁白"))
        .accessibilityIdentifier("editor.timeline.voiceover.waveform")
    }
}
