import AppKit
import SwiftUI

/// Reuse the rendered peaks on the first drag frame. A finer (or wider)
/// window is sampled off the main thread only when the existing samples
/// no longer cover the viewport or become too far apart.
@MainActor
final class TimelineScaleWaveform {
    private let source: WaveformEnvelopeRequest
    private let wave = CAShapeLayer()
    private let mask = CAShapeLayer()
    private let selected = CAShapeLayer()
    private let selectedMask = CAShapeLayer()
    private var rendered: WaveformEnvelopeResult?
    private var requested: WaveformEnvelopeRequest?
    private var worker: WaveformEnvelopeWork?
    private var scale: CGFloat = 0
    private var origin: CGFloat = 0
    private var expanded = false

    init(layer: CALayer, request: WaveformEnvelopeRequest, last: WaveformEnvelopeResult?) {
        source = request
        if let last, last.request.channels == request.channels { rendered = last }
        wave.zPosition = 3
        wave.mask = mask
        layer.addSublayer(wave)
        selected.zPosition = wave.zPosition
        selected.mask = selectedMask
        layer.addSublayer(selected)
    }

    func cancel() {
        worker?.cancel()
        worker = nil
        requested = nil
    }

    func show(in frame: CGRect, slots: CGPath, highlighted: CGPath, origin: CGFloat, width: CGFloat,
              expanded: Bool, color: CGColor, inverse: CGColor) {
        guard source.duration > 0 else { return }
        self.origin = origin
        self.expanded = expanded
        scale = width / source.duration
        wave.frame = frame
        wave.fillColor = color
        mask.frame = wave.bounds
        mask.path = slots
        selected.isHidden = highlighted.isEmpty
        if !highlighted.isEmpty {
            selected.frame = frame
            selected.fillColor = inverse
            selectedMask.frame = selected.bounds
            selectedMask.path = highlighted
        }
        draw()

        let left = min(max(0, -origin), width)
        let right = min(max(left, frame.width - origin), width)
        if let request = requested ?? rendered?.request {
            let step = request.duration * scale / CGFloat(max(request.count - 1, 1))
            if request.start * scale <= left + 1,
               (request.start + request.duration) * scale >= right - 1,
               step >= 0.85 && step <= 3.6 { return }
        }
        let visible = EditorTimelineWaveformPresentation.visibleWindow(
            documentWidth: width, outputDuration: source.duration, visibleRange: left...right)
        let next = WaveformEnvelopeRequest(channels: source.channels,
            count: WaveformEnvelopeRequest.sampleCount(for: visible.width),
            start: visible.outputStart, duration: visible.outputDuration)
        requested = next
        if worker == nil {
            worker = WaveformEnvelopeWork { [weak self] result in
                Task { @MainActor in
                    guard let self, self.requested == result.request else { return }
                    self.rendered = result
                    self.requested = nil
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    self.draw()
                    CATransaction.commit()
                }
            }
        }
        worker?.submit(next)
    }

    private func draw() {
        guard let rendered, rendered.samples.count > 1, rendered.request.duration > 0 else { return }
        let x = origin + rendered.request.start * scale
        let step = rendered.request.duration * scale / CGFloat(rendered.samples.count - 1)
        let start = max(0, Int(floor(-x / step)) - 1)
        let end = min(rendered.samples.count - 1, Int(ceil((wave.bounds.width - x) / step)) + 1)
        guard end > start else {
            wave.path = nil
            selected.path = nil
            return
        }
        let shape = WaveformEnvelopeShape(samples: Array(rendered.samples[start...end]), expansion: expanded ? 1 : 0)
        let frame = CGRect(x: 0, y: 0, width: CGFloat(end - start) * step, height: wave.bounds.height)
        wave.path = shape.path(in: frame).offsetBy(dx: x + CGFloat(start) * step, dy: 0).cgPath
        // One sampled contour, two complementary regions. Selecting a
        // different cut never requests or resamples any audio.
        selected.path = selected.isHidden ? nil : wave.path
    }
}
