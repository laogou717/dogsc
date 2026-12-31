import Foundation
import RecorderCore

struct ExportSheetSession {
    var activeOutputURL: URL?
    var activeOutputKind: ExportOutputKind = .video
    var activeDuration: TimeInterval = 0
    var activeVideoCodec: ExportVideoCodec = .h264
    var activeDimensions: CanvasDimensions?
    var activeFrameRate: OutputFrameRate = .fps60
    var activeQuality: ExportQuality = .high
    var continuedInBackground = false
}
