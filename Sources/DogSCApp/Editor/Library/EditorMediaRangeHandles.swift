import AppKit
import SwiftUI

/// Video uses the exact bounds of the artwork. Its ears occupy the gap
/// between cards. Only waveforms reserve space inside their transport.
struct MediaExcerptScale {
    let width: CGFloat
    let duration: Double
    var video = false
    var gutter: CGFloat { video ? 0 : (width < 100 ? 6 : 8) }
    var span: CGFloat { max(1, width - 2 * gutter) }

    func x(_ time: Double) -> CGFloat {
        guard duration > 0 else { return gutter }
        return gutter + span * min(1, max(0, time / duration))
    }

    func time(_ x: CGFloat) -> Double {
        duration * min(1, max(0, (x - gutter) / span))
    }

    func adjusted(_ initial: ClosedRange<Double>, leading: Bool, by dx: CGFloat,
                  fine: Bool = false) -> ClosedRange<Double> {
        let delta = fine ? dx * min(0.01, duration / span / 4) : dx / span * duration
        let minimum = min(0.05, duration)
        if leading {
            let start = min(initial.upperBound - minimum, initial.lowerBound + delta)
            return max(0, start)...initial.upperBound
        }
        let end = max(initial.lowerBound + minimum, initial.upperBound + delta)
        return initial.lowerBound...min(duration, end)
    }
}

/// A parent's rectangular card drag otherwise masks the part of the
/// trim grips in the inter-column gap. Leave the caption and row gap alone.
struct MediaCardHitRegion: Shape {
    let video: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        if video {
            let bleed = MediaBinSpacing.columns / 2
            let height = min(rect.height, rect.width / 1.6)
            path.addRect(CGRect(x: rect.minX - bleed, y: rect.minY, width: bleed, height: height))
            path.addRect(CGRect(x: rect.maxX, y: rect.minY, width: bleed, height: height))
        }
        return path
    }
}

struct MediaTrim {
    let leading: Bool
    let translation: CGFloat
    let bounds: ClosedRange<Double>
    var time: Double { leading ? bounds.lowerBound : bounds.upperBound }
}

/// Shared by the filmstrip, the bin waveform and the preview transport.
/// The blue ears sit outside the chosen interval. Only the ears accept input.
struct EditorMediaRangeHandles: View {
    let source: EditorMediaExcerpt
    let scale: MediaExcerptScale
    let height: CGFloat
    let hovered: Bool
    var video: Bool { scale.video }
    private var clearance: CGFloat { video && scale.width >= 64 ? max(0, 57 - height) : 0 }
    private var hitHeight: CGFloat { max(1, min(42, height - clearance)) }
    private var earHeight: CGFloat { min(hitHeight, min(26, max(17, scale.width * 0.11))) }
    @Binding var trim: MediaTrim?
    @GestureState private var dragging = false

    var body: some View {
        let selection = trim?.bounds ?? source.bounds
        let start = scale.x(selection.lowerBound)
        let end = scale.x(selection.upperBound)
        let marked = trim != nil || source.range != nil
        ZStack(alignment: .leading) {
            if (hovered || marked) && scale.duration > 0.05 {
                if video && marked {
                    HStack(spacing: 0) {
                        Color.black.opacity(0.42).frame(width: selection.lowerBound > 0 ? start : 0)
                        Spacer(minLength: 0)
                        Color.black.opacity(0.42).frame(width: selection.upperBound < scale.duration ? max(0, scale.width - end) : 0)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: scale.width < 64 ? 4 : 9, style: .continuous))
                    .allowsHitTesting(false)
                }
                if marked || video {
                    // Join a tall ear to a straight side. With a short
                    // waveform there is no room for two more inner corners.
                    let outset: CGFloat = video ? 1.25 : 0
                    let radius = video ? (scale.width < 64 ? 4 : 9) + outset : min(4, max(0, (height - earHeight) / 2))
                    let left = video && start > 0 ? 3 : radius
                    let right = video && end < scale.width ? 3 : radius
                    let box = UnevenRoundedRectangle(topLeadingRadius: left, bottomLeadingRadius: left,
                        bottomTrailingRadius: right, topTrailingRadius: right, style: .continuous)
                    box.strokeBorder(EditorTheme.accent, lineWidth: 1.5)
                        .padding(-outset)
                        .frame(width: max(0, end - start), height: height)
                        .offset(x: start).allowsHitTesting(false)
                }
                let inset = min(5, max(0, (end - start - 10) / 2))
                handle(leading: true, x: start, inset: inset)
                handle(leading: false, x: end, inset: inset)
            }
        }
        .frame(width: scale.width, height: height, alignment: .leading)
        .onChange(of: dragging) { _, active in if !active { trim = nil } }
        .transaction { $0.animation = nil }
    }

    private func handle(leading: Bool, x: CGFloat, inset: CGFloat) -> some View {
        let side = video ? min(MediaBinSpacing.columns / 2, scale.width < 100 ? 5.5 : 6.5) : scale.gutter
        let outside = video ? MediaBinSpacing.columns / 2 : 0
        let outer = min((leading ? x : scale.width - x) + outside, min(16, max(11, scale.width * 0.12)))
        let overlap: CGFloat = video ? 0 : 1
        let label = appLocalized(leading ? "入点" : "出点")
        // Apply only the latest movement at the current sensitivity, so
        // pressing or releasing Option mid-drag never moves the cut.
        func adjusted(_ previous: MediaTrim?, _ drag: DragGesture.Value) -> MediaTrim {
            let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
            let translation = drag.translation.width
            let delta = translation - (previous?.translation ?? 0)
            let bounds = scale.adjusted(previous?.bounds ?? source.bounds, leading: leading, by: delta,
                                        fine: flags.contains(.option))
            return MediaTrim(leading: leading, translation: translation, bounds: bounds)
        }
        return UnevenRoundedRectangle(topLeadingRadius: 4, bottomLeadingRadius: 4,
                                      bottomTrailingRadius: 0, topTrailingRadius: 0)
            .fill(EditorTheme.accent)
            .overlay {
                VStack(spacing: 2) {
                    ForEach(0..<3, id: \.self) { _ in Circle().fill(.white).frame(width: 1.75, height: 1.75) }
                }
            }
            .frame(width: side + overlap, height: earHeight)
            .rotationEffect(.degrees(leading ? 0 : 180))
            // Keep a clear path to drag even the shortest selected clip.
            .padding(leading ? .trailing : .leading, inset - overlap)
            .frame(width: outer + inset, height: hitHeight, alignment: leading ? .trailing : .leading)
            .contentShape(Rectangle())
            .editorCursor(.resizeLeftRight)
            .highPriorityGesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($dragging) { _, active, _ in active = true }
                .onChanged { drag in
                    if trim == nil { source.pause() }
                    trim = adjusted(trim, drag)
                }
                .onEnded { drag in
                    // GestureState resets on mouse-up. Keep the accumulated
                    // fine adjustments alive until this final update.
                    source.select(adjusted(trim, drag).bounds)
                    trim = nil
                })
            .onTapGesture(count: 2) { source.select(nil) }
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityValue(EditorView.transportTimestamp(leading ? source.bounds.lowerBound : source.bounds.upperBound))
            .accessibilityAdjustableAction { direction in
                let step = min(0.1, scale.duration / 10) * scale.span / scale.duration
                source.select(scale.adjusted(source.bounds, leading: leading, by: direction == .increment ? step : -step))
            }
            .help(label + " · " + appLocalized("按住 ⌥ 拖动微调，双击恢复整段"))
            .offset(x: leading ? x - outer : x - inset, y: clearance / 2)
    }
}
