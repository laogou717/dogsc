import Foundation
import QuartzCore

final class PreviewLayerRetirementRequest: @unchecked Sendable {
    weak var layer: CAMetalLayer?
    let generation: UInt64

    init(layer: CAMetalLayer, generation: UInt64) {
        self.layer = layer
        self.generation = generation
    }
}
