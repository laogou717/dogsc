import SwiftUI
import RecorderCore

/// Live drag feedback is scoped to these strips. The expensive members of
/// the lane (filmstrips and envelopes) keep their own identities and scale.
/// Only an insertion with room for a trailing piece needs a second strip.
struct TimelineInsertionStrip<Content: View>: View {
    let preview: EditorRecordingDropPreview
    let width: CGFloat
    let height: CGFloat
    let viewport: ClosedRange<CGFloat>
    let overlayMarker: CGFloat?
    @ViewBuilder let content: () -> Content

    var body: some View {
        let gap = preview.gap
        content()
            .offset(x: -(gap?.reserve ?? 0))
            .overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    if let gap, let item = preview.item {
                        let right = min(viewport.upperBound, width)
                        // Project a split, never stretch a thumbnail or its waveform.
                        if gap.trailing < right {
                            content()
                                .offset(x: -gap.seam)
                                .frame(width: right - gap.trailing, height: height, alignment: .leading)
                                .clipped()
                                .background(EditorTheme.chromeBar)
                                .offset(x: gap.trailing)
                        }
                        let slot = max(1, min(gap.advance, right - gap.leading))
                        TimelineIncomingClip(item: item, width: slot, height: max(height - 12, 1), fullWidth: gap.advance)
                            .frame(width: slot, height: height)
                            .background(EditorTheme.chromeBar)
                            .offset(x: gap.leading)
                        TimelineInsertionNeedle(x: gap.leading, height: height, viewport: viewport,
                                               label: slot < 94 ? item.label : nil)
                    } else if let location = preview.location, location.lane == nil {
                        let title = preview.item?.kind == .audio ? appLocalized("添加到音轨")
                            : location.time == location.duration ? appLocalized("添加到末尾")
                            : preview.item?.label ?? appLocalized("插入到这里")
                        TimelineInsertionNeedle(x: location.x, height: height, viewport: viewport, label: title)
                    } else if let overlayMarker {
                        TimelineInsertionNeedle(x: overlayMarker, height: height, viewport: viewport,
                                               label: appLocalized("插入到这里"))
                    }
                }
                .frame(width: width, height: height, alignment: .topLeading)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
    }
}

struct TimelineInsertionNeedle: View {
    let x: CGFloat
    let height: CGFloat
    let viewport: ClosedRange<CGFloat>
    let label: String?
    var glyph: TimelineGlyph.Kind = .plus

    var body: some View {
        ZStack(alignment: .topLeading) {
            Capsule().fill(EditorTheme.accent).frame(width: 2, height: height - 2)
                .offset(x: x - 1, y: 1)
            Circle().fill(EditorTheme.accent).frame(width: 7, height: 7)
                .offset(x: x - 3.5, y: -1)
            if let label {
                let after = viewport.upperBound - x >= min(162, x - viewport.lowerBound)
                let available = max(1, min(196, (after ? viewport.upperBound - x : x - viewport.lowerBound) - 9))
                HStack(spacing: 4) {
                    TimelineGlyph(kind: glyph, size: 11)
                    Text(label).font(.appUI(size: 11, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                }
                .foregroundStyle(.white).padding(.horizontal, 7).frame(height: 19)
                .background(EditorTheme.accent, in: RoundedRectangle(cornerRadius: 5))
                .frame(width: available, alignment: after ? .leading : .trailing)
                .offset(x: after ? x + 5 : x - available - 5, y: 5)
            }
        }
    }
}

private struct TimelineIncomingClip: View {
    let item: EditorRecordingDropPreview.Item
    let width: CGFloat
    let height: CGFloat
    let fullWidth: CGFloat
    // A long recording may expose only a few of the cached peaks. Fill
    // between them so a zoomed-in drag still reads as an audio waveform.
    private static func envelope(_ samples: ArraySlice<Double>, width: CGFloat) -> [Double] {
        let values = Array(samples)
        let columns = Int(min(2048, max(1, width / 4)))
        guard columns > values.count, !values.isEmpty else { return values }
        return (0..<columns).map { index in
            let position = Double(index) / Double(columns - 1) * Double(values.count - 1)
            let i = Int(position)
            let next = values[min(i + 1, values.count - 1)]
            return values[i] + (next - values[i]) * (position - Double(i))
        }
    }

    @State private var entered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let hue: EditorTimelineHue = switch item.kind {
        case .audio: .audio
        case .video: .primary
        case .image: .picture
        case .animation: .animation
        }
        ZStack(alignment: .leading) {
            hue.clipFill(.selected)
            if let image = item.thumbnail {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    .frame(width: min(width, height * 2.1), height: height).clipped()
                    .mask(LinearGradient(stops: [.init(color: .black, location: 0.62),
                                                 .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing))
            }
            if !item.waveform.isEmpty {
                let visibleBars = Int(ceil(CGFloat(item.waveform.count) * min(1, width / max(1, fullWidth))))
                WaveformBars(samples: Self.envelope(item.waveform.prefix(visibleBars), width: width))
                    .opacity(0.7).padding(.vertical, 4)
            }
            if width >= 94 {
                HStack(spacing: 5) {
                    TimelineGlyph(kind: hue.glyph, size: 12)
                    Text(item.label).font(.appUI(size: 11, weight: .medium)).lineLimit(1).truncationMode(.middle)
                }
                .foregroundStyle(.white).padding(.horizontal, 6).frame(height: 19)
                .background(.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 5))
                .padding(.horizontal, 6)
            }
        }
        .frame(width: width, height: height)
        .overlay(alignment: .bottom) { Rectangle().fill(EditorTheme.accent).frame(height: 2) }
        .clipShape(RoundedRectangle(cornerRadius: min(height / 4, 8), style: .continuous))
        // Animate only pickup. Time, width and cursor position stay exact.
        .offset(y: entered || reduceMotion ? 0 : -4)
        .opacity(entered || reduceMotion ? 1 : 0.52)
        .onAppear {
            withAnimation(.timingCurve(0.18, 0.82, 0.26, 1, duration: 0.15)) { entered = true }
        }
    }
}

struct TimelineLaneDropIndicator: View {
    let preview: EditorRecordingDropPreview
    let lane: TimelineLane
    let viewport: ClosedRange<CGFloat>

    var body: some View {
        GeometryReader { proxy in
            if let location = preview.location, location.lane == lane {
                let height = max(1, min(36, proxy.size.height - 6))
                if let item = preview.item?.limited(to: location.duration - location.time), let seconds = item.duration {
                    let available = max(1, viewport.upperBound - location.x)
                    let scale = location.width / max(0.001, location.duration)
                    let full = max(1, (preview.item?.duration ?? seconds) * scale)
                    TimelineIncomingClip(item: item, width: min(available, max(1, seconds * scale)), height: height, fullWidth: full)
                        .offset(x: location.x, y: (proxy.size.height - height) / 2)
                }
                Capsule().fill(EditorTheme.accent).frame(width: 2).offset(x: location.x - 1)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct TimelineProjectedClip: Equatable {
    let x: CGFloat
    let width: CGFloat
    let split: CGFloat?
    let advance: CGFloat

    init(start: Double, end: Double, scale: CGFloat, minimum: CGFloat,
         gap: TimelineInsertionGap?, splitAtCut: Bool = false) {
        let move = gap?.projection(start: start, end: end, split: splitAtCut)
        x = start * scale + (move?.delta ?? 0)
        width = max((end - start) * scale + (move?.extra ?? 0), minimum)
        split = move?.cut
        advance = split == nil ? 0 : gap?.advance ?? 0
    }

    /// Only clips cut by a viewport edge need a new label position. A
    /// split preview already crops its own two halves at full native size.
    func labelWindow(in viewport: ClosedRange<CGFloat>) -> ClosedRange<CGFloat>? {
        guard split == nil else { return nil }
        let window = EditorTimelineClipGeometry.interactionRange(segmentOriginX: x,
            segmentWidth: width, documentRange: viewport)
        guard window.upperBound > window.lowerBound,
              window.lowerBound > 0 || window.upperBound < width else { return nil }
        return window
    }
}

extension View {
    /// Clip only the crossing view into two native-scale pieces. Other
    /// cells, including every cell outside a drag, stay on the fast path.
    @ViewBuilder
    func projectingSplit(_ placement: TimelineProjectedClip) -> some View {
        if let cut = placement.split, cut > 0, cut < placement.width {
            ZStack(alignment: .leading) {
                frame(width: placement.width).frame(width: cut, alignment: .leading).clipped()
                frame(width: placement.width).frame(width: placement.width - cut, alignment: .trailing)
                    .clipped().offset(x: cut + placement.advance)
            }
            .frame(width: placement.width, alignment: .leading)
            .allowsHitTesting(false)
        } else {
            self
        }
    }
}
