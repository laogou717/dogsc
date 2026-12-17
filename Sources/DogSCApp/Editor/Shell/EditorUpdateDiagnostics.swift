import Foundation
import QuartzCore
import os

/// Enable alongside Metal diagnostics with DOGSC_PREVIEW_DIAGNOSTICS=1.
/// Measure UI callback spacing separately from CPU work. No idle timer and
/// no per-frame log, document data, or image capture.
@MainActor
final class EditorUpdateDiagnostics {
    enum Metric: String, Sendable {
        case inspectorInterval, primaryViewport, overlayViewport, canvasLayout
    }

    static let shared: EditorUpdateDiagnostics? =
        ProcessInfo.processInfo.environment["DOGSC_PREVIEW_DIAGNOSTICS"] == "1" ? .init() : nil
    private var samples: [Metric: [Double]] = [:]

    func start() -> CFTimeInterval { CACurrentMediaTime() }

    func record(_ metric: Metric, since start: CFTimeInterval?) {
        guard let start else { return }
        if samples.isEmpty {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                self?.flush()
            }
        }
        if (samples[metric]?.count ?? 0) < 2048 {
            samples[metric, default: []].append((CACurrentMediaTime() - start) * 1000)
        }
    }

    private func flush() {
        let batch = samples
        samples = [:]
        DispatchQueue.global(qos: .utility).async {
            let log = Logger(subsystem: "cn.laogou.dogsc", category: "editor-updates")
            for (metric, values) in batch where !values.isEmpty {
                let sorted = values.sorted()
                let summary = String(format: "n=%d p50=%.3f p95=%.3f max=%.3f ms", sorted.count,
                                     sorted[(sorted.count - 1) / 2], sorted[(sorted.count - 1) * 95 / 100],
                                     sorted[sorted.count - 1])
                log.info("\(metric.rawValue, privacy: .public) \(summary, privacy: .public)")
            }
        }
    }
}
