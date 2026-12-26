import AppKit
import RecorderCore
import SwiftUI

/// Only this view and the small time label read the playback clock.
struct EditorAudioWaveform: View {
    let source: EditorMediaExcerpt
    let title: String
    let hovered: Bool
    let audition: (Double?) -> Void
    let provider: () -> NSItemProvider
    @Binding var hint: Double?
    @State private var samples: [Double] = []
    @State private var trim: MediaTrim?
    @Environment(\.libraryPageActive) private var active

    var body: some View {
        GeometryReader { geometry in
            let scale = MediaExcerptScale(width: geometry.size.width, duration: source.duration)
            let selection = trim?.bounds ?? source.bounds
            let start = scale.x(selection.lowerBound)
            let end = scale.x(selection.upperBound)
            let marked = trim != nil || source.range != nil
            let length = max(0, end - start)
            ZStack(alignment: .leading) {
                if marked {
                    Rectangle().fill(EditorTheme.selectionWash)
                        .frame(width: length).offset(x: start)
                }
                bars(scale: scale, start: start, end: end, marked: marked)
                    .padding(.vertical, min(3, geometry.size.height * 0.1))
                    .contentShape(Rectangle())
                    .onTapGesture { point in
                        guard source.duration > 0 else { return }
                        audition(scale.time(point.x))
                    }
                    .onDrag(provider) { EditorAudioDragLabel(title: title) }
                    .help(appLocalized("点击波形试听，拖动两端选段，拖到时间线添加。"))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(appLocalized("试听") + " " + title)
                    .accessibilityValue(EditorMediaTimeBadge.duration(source.position))
                    .accessibilityAction { audition(nil) }
                    .accessibilityAdjustableAction { direction in
                        let step = min(5, source.duration * 0.05)
                        audition(source.position + (direction == .increment ? step : -step))
                    }
                EditorMediaRangeHandles(source: source, scale: scale, height: geometry.size.height,
                                        hovered: hovered, trim: $trim)
            }
            .onContinuousHover { phase in
                guard trim == nil else { return }
                if case let .active(p) = phase { hint = scale.time(p.x) }
                else { hint = nil }
            }
            .onChange(of: trim?.time) { _, value in hint = value }
            .transaction { $0.animation = nil }
        }
        .task(id: active ? source.path : nil) {
            guard active else { return }
            let cache = MediaThumbnailCache.shared
            let asset = MediaAsset(path: source.path, kind: .audio)
            samples = cache.cachedWaveform(for: asset) ?? []
            let seconds = await cache.duration(for: source.path)
            guard !Task.isCancelled else { return }
            source.loadDuration(seconds)
            let bars = await cache.waveform(for: asset)
            guard !Task.isCancelled else { return }
            samples = bars
        }
    }

    /// The moving boundary is the colour of the actual peaks. There is no
    /// second progress strip or playhead line obscuring the waveform.
    private func bars(scale: MediaExcerptScale, start: CGFloat, end: CGFloat, marked: Bool) -> some View {
        let origin = scale.x(source.listeningBounds.lowerBound)
        let played = trim == nil ? max(0, scale.x(source.position) - origin) : 0
        return ZStack(alignment: .leading) {
            if marked { EditorTheme.tertiaryText.opacity(0.35) }
            EditorTheme.secondaryText.opacity(0.70)
                .frame(width: marked ? max(0, end - start) : scale.width)
                .offset(x: marked ? start : 0)
            EditorTheme.accent.frame(width: played).offset(x: origin)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .mask { WaveformBars(samples: samples, ink: .white).padding(.horizontal, scale.gutter) }
        .overlay {
            if samples.isEmpty {
                AppLineIcon(kind: .waveform, size: 12).foregroundStyle(EditorTheme.tertiaryText)
                    .allowsHitTesting(false)
            }
        }
    }
}
