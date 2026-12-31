import CoreImage
import Foundation
import RecorderCore

enum SharedFrameCompositor {
    static func composite(
        _ plan: FrameRenderPlan,
        resources: SharedFrameRenderResources,
        extent: CGRect
    ) -> CIImage? {
        guard extent.width > 0, extent.height > 0 else { return nil }
        let scene = plan.scene
        let background = resources.preparedBackground
            ?? SharedFrameRenderer.backgroundImage(
                scene: scene.background,
                canvasRect: extent,
                wallpaperSource: resources.wallpaper,
                time: scene.time
            )
        return SharedFrameRenderer.render(
            scene: scene,
            resources: resources,
            over: background
        ).cropped(to: extent)
    }
}
