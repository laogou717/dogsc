import RecorderCore
import SwiftUI

/// A hover runs once on a private clock. Resting cells neither subscribe to
/// the programme playhead nor keep a display link, timer or WebKit view alive.
struct InkArtworkPreview: View {
    let design: StickerDesign
    let width: Double
    let hovering: Bool
    var rotation: Double? = nil
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var progress: Double = 1

    var body: some View {
        GeometryReader { proxy in
            if let g = InkGeometry(design, width: width) {
                let final = g.paintSize(g.kind.hasBox ? 0 : 1)
                let angle = (rotation ?? g.kind.initialRotation) * Double.pi / 180
                let c = abs(cos(angle)), s = abs(sin(angle))
                let scale = min(proxy.size.width / (c * final.width + s * final.height),
                                proxy.size.height / (s * final.width + c * final.height))
                let delta = g.paintOffset(progress, rotation: angle)
                if let raster = InkRenderer.raster(g, progress: progress, pixelsPerPoint: max(0.1, scale * 2)) {
                    let size = raster.size
                    Image(decorative: raster.image, scale: 1).resizable().interpolation(.high)
                        .frame(width: size.width * scale, height: size.height * scale)
                        .rotationEffect(.radians(angle))
                        .position(x: proxy.size.width / 2 + delta.x * scale, y: proxy.size.height / 2 + delta.y * scale)
                }
            }
        }
        .clipped()
        .accessibilityHidden(true)
        .transaction { $0.animation = nil }
        .task(id: hovering && !reduced) {
            guard hovering, !reduced, let pen = design.motion, pen.duration > 0 else { progress = 1; return }
            let clock = ContinuousClock()
            let start = clock.now
            while !Task.isCancelled {
                let elapsed = (clock.now - start).components
                let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                progress = min(1, seconds / pen.duration)
                if progress >= 1 { break }
                do { try await Task.sleep(for: .milliseconds(16)) } catch { break }
            }
        }
    }
}
