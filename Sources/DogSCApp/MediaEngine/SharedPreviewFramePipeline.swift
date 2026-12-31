import AppKit
import AVFoundation
import CoreImage
import Metal
import os
import QuartzCore
import RecorderCore
import SwiftUI

struct PreviewRenderJob: @unchecked Sendable {
    let generation: UInt64
    let drawable: any CAMetalDrawable
    let presentationEpochID: UInt64
    let diagnostics: PreviewFrameDiagnostics.Frame?
    let plan: FrameRenderPlan
    let effectPrewarmPlans: [FrameRenderPlan]
    let resources: SharedFrameRenderResources
    let canvasSize: CompositionSize
    let destinationPixelSize: CGSize
    let colorProfile: CoreImageFrameColorProfile
    let colorContract: FrameColorContract?
    let metalLayer: CAMetalLayer
    let isPausedFrame: Bool
    let includesCamera: Bool
    let includesScreen: Bool
    var playbackLoad: PreviewFrameLoad?
    var preparedPicture: PlaybackPreparation.Picture?
    var monitorSubtitle: FrameSubtitleScene?
}

struct PreviewVisualSignature: Equatable {
    let plan: FrameRenderPlan
    let contentRevision: UInt64
    let backingScale: CGFloat
    let destinationPixelSize: CGSize
    let colorContract: FrameColorContract?
    var insertedImageFrame: CIImage? = nil
    var stickerSamples: [UUID: String] = [:]
    var suppressCamera: Bool = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.contentRevision == rhs.contentRevision,
              lhs.insertedImageFrame === rhs.insertedImageFrame,
              lhs.stickerSamples == rhs.stickerSamples,
              lhs.suppressCamera == rhs.suppressCamera,
              lhs.backingScale == rhs.backingScale,
              lhs.destinationPixelSize == rhs.destinationPixelSize,
              lhs.colorContract == rhs.colorContract,
              lhs.plan.frameRate == rhs.plan.frameRate else {
            return false
        }

        if case .dynamicFlow = lhs.plan.scene.background.source,
           lhs.plan.scene.time != rhs.plan.scene.time {
            return false
        }
        return scenesMatchVisually(
            lhs.plan.scene,
            rhs.plan.scene,
            samples: lhs.stickerSamples, ignoreCamera: lhs.suppressCamera
        )
    }

    private static func scenesMatchVisually(
        _ lhs: FrameScene,
        _ rhs: FrameScene,
        samples: [UUID: String], ignoreCamera: Bool
    ) -> Bool {
        guard lhs.canvasSize == rhs.canvasSize,
              lhs.color == rhs.color,
              lhs.background == rhs.background,
              lhs.screen == rhs.screen,
              ignoreCamera || lhs.camera == rhs.camera,
              lhs.stickers.elementsEqual(rhs.stickers, by: { left, right in
                  var previous = left
                  if samples[left.id] != nil { previous.sourceTime = right.sourceTime }
                  return previous == right
              }),
              lhs.stickerBackdrop == rhs.stickerBackdrop,
              animationsMatch(lhs.animations, rhs.animations),
              lhs.subtitle == rhs.subtitle,
              lhs.videos == rhs.videos,
              insertedMotionsMatch(lhs.insertedMotion, rhs.insertedMotion) else {
            return false
        }
        return lhs.cursor == rhs.cursor && lhs.layerOrder == rhs.layerOrder
    }

    private static func insertedMotionsMatch(_ lhs: FrameInsertedMotionScene?, _ rhs: FrameInsertedMotionScene?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return lhs.sourcePath == rhs.sourcePath
            && lhs.properties == rhs.properties
            && lhs.elementEdits == rhs.elementEdits
            && motionFrame(lhs.localTime) == motionFrame(rhs.localTime)
    }

    private static func motionFrame(_ time: TimeInterval) -> Double {
        (time * HTMLMotionPreviewBuffer.frameRate + 1e-6).rounded(.down)
    }

    private static func animationsMatch(_ lhs: [FrameAnimationScene], _ rhs: [FrameAnimationScene]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { left, right in
            var left = left, right = right
            left.localTime = motionFrame(left.localTime)
            right.localTime = motionFrame(right.localTime)
            return left == right
        }
    }

}

struct PreviewStickerLayerCache {
    private struct Entry {
        let source: CIImage
        let geometry: FrameStickerScene
        let canvas: CGRect
        var image: CIImage
        var persistent: Bool
    }
    private var previous: [UUID: Entry] = [:]
    let byteBudget: Int

    init(byteBudget: Int = 48 * 1_024 * 1_024) { self.byteBudget = byteBudget }

    mutating func reset() { previous.removeAll() }

    mutating func layers(for scene: FrameScene, resources: SharedFrameRenderResources) -> [UUID: CIImage] {
        guard !scene.stickers.isEmpty else { reset(); return [:] }
        let canvas = CGRect(x: 0, y: 0, width: max(scene.canvasSize.width, 2), height: max(scene.canvasSize.height, 2))
        var next: [UUID: Entry] = [:]
        var result: [UUID: CIImage] = [:]
        var remaining = CGFloat(byteBudget)
        var retainedSources = Set<ObjectIdentifier>()
        for sticker in scene.stickers {
            guard let source = resources.timedStickers[sticker.id] ?? resources.stickers[sticker.relativePath] else { continue }
            var geometry = sticker
            geometry.sourceTime = 0
            var entry: Entry
            let repeated: Bool
            if let old = previous[sticker.id], old.geometry == geometry,
               old.source === source, old.canvas == canvas {
                entry = old
                repeated = true
            } else {
                guard let layer = SharedFrameOverlayRenderer.stickerLayer(source: source, scene: sticker,
                    canvasRect: canvas) else { continue }
                entry = Entry(source: source, geometry: geometry, canvas: canvas, image: layer, persistent: false)
                repeated = false
            }
            let area = entry.image.extent.intersection(canvas).integral
            let id = ObjectIdentifier(source)
            let sourceCost = retainedSources.contains(id) ? 0 : source.extent.width * source.extent.height * 4
            let cost = area.width * area.height * 8 + sourceCost
            if !area.isEmpty, cost > 0, cost <= remaining, next.count < 24 {
                if repeated && !entry.persistent {
                    entry.image = entry.image.cropped(to: area).insertingIntermediate(cache: true)
                    entry.persistent = true
                }
                remaining -= cost
                retainedSources.insert(id)
                next[sticker.id] = entry
            }
            result[sticker.id] = entry.image
        }
        previous = next
        return result
    }
}

struct PreviewPreparedBackgroundCache {
    private struct Key: Equatable {
        let scene: FrameBackgroundScene
        let canvasSize: CompositionSize
        let wallpaperRevision: UInt64
    }

    private var key: Key?
    private var value: CIImage?

    mutating func image(
        scene: FrameBackgroundScene,
        canvasSize: CompositionSize,
        wallpaperSource: CIImage?,
        wallpaperRevision: UInt64
    ) -> CIImage? {
        if case .dynamicFlow = scene.source {
            key = nil
            value = nil
            return nil
        }
        if scene.source.isVideo {
            key = nil
            value = nil
            return nil
        }
        let nextKey = Key(
            scene: scene,
            canvasSize: canvasSize,
            wallpaperRevision: wallpaperRevision
        )
        if key == nextKey, let value {
            return value
        }
        let canvasRect = CGRect(
            x: 0,
            y: 0,
            width: max(canvasSize.width, 2),
            height: max(canvasSize.height, 2)
        )
        let nextValue = SharedFrameRenderer.backgroundImage(
            scene: scene,
            canvasRect: canvasRect,
            wallpaperSource: wallpaperSource
        ).insertingIntermediate(cache: true)
        key = nextKey
        value = nextValue
        return nextValue
    }

    mutating func reset() {
        key = nil
        value = nil
    }
}

struct PreviewPresentationEpoch: Equatable, Sendable {
    let mediaGeneration: UInt64?
    let discontinuityID: UInt64?
    let isPlaying: Bool
}

struct PreviewCameraFrameContinuityPolicy {
    private var pendingEpoch: PreviewPresentationEpoch?
    private var pendingSource: UUID?
    private var waitingSince: CFTimeInterval = 0

    mutating func shouldHoldMissingCamera(
        epoch: PreviewPresentationEpoch, source: UUID?, required: Bool,
        awaitingDecode: Bool, canRetry: Bool, now: CFTimeInterval
    ) -> Bool {
        if required { return true }
        if !epoch.isPlaying { return awaitingDecode || canRetry }
        if pendingEpoch != epoch || pendingSource != source {
            pendingEpoch = epoch
            pendingSource = source
            waitingSince = now
        }
        return now - waitingSince < 0.12
    }

    static func canUseCachedFrame(
        cachedMediaGeneration: UInt64?,
        cachedDiscontinuityID: UInt64?,
        currentMediaGeneration: UInt64,
        currentDiscontinuityID: UInt64,
        presentationIsPaused: Bool
    ) -> Bool {
        guard cachedMediaGeneration == currentMediaGeneration else { return false }
        return cachedDiscontinuityID == currentDiscontinuityID
            || presentationIsPaused
    }
}

enum PreviewPresentationVisibilityPolicy {
    static func shouldSuspend(
        hasWindow: Bool,
        isMiniaturized: Bool,
        isVisible: Bool,
        isApplicationActive: Bool = true
    ) -> Bool {
        !hasWindow || isMiniaturized || !isVisible || !isApplicationActive
    }
}

enum PreviewLayerRetirementPolicy {
    static func shouldFinalize(
        requestedGeneration: UInt64,
        latestGeneration: UInt64,
        isSuspended: Bool,
        ownsRequestedLayer: Bool
    ) -> Bool {
        requestedGeneration == latestGeneration
            && isSuspended
            && ownsRequestedLayer
    }
}

enum PreviewRenderValidity {
    static func shouldDiscardBeforeRendering(
        isPausedFrame: Bool,
        generation: UInt64,
        latestGeneration: UInt64
    ) -> Bool {
        isPausedFrame && generation != latestGeneration
    }

    static func shouldPresent(
        jobEpochID: UInt64,
        latestEpochID: UInt64
    ) -> Bool {
        jobEpochID == latestEpochID
    }
}

struct SharedPreviewPlaybackFrame: Sendable {
    let renderPlan: FrameRenderPlan
    let semanticScene: FrameScene
}

typealias SharedPreviewPlaybackFrameProvider = @Sendable (
    EditorPlaybackRenderTick
) -> SharedPreviewPlaybackFrame

enum SharedPreviewFramePipeline {
    nonisolated static func rasterPlan(_ plan: FrameRenderPlan) -> FrameRenderPlan {
        var result = plan
        result.outputDuration = 0
        return result
    }

    nonisolated static func orientedFrame(
        _ image: CIImage,
        preferredTransform: CGAffineTransform
    ) -> CIImage {
        VideoExporter.orientVideoFrameForDisplay(
            image,
            preferredTransform: preferredTransform
        )
    }

    nonisolated static func render(
        plan: FrameRenderPlan,
        resources: SharedFrameRenderResources
    ) -> CIImage? {
        let scene = plan.scene
        let extent = CGRect(
            x: 0,
            y: 0,
            width: max(scene.canvasSize.width, 2),
            height: max(scene.canvasSize.height, 2)
        )
        let image = SharedFrameCompositor.composite(
            plan,
            resources: resources,
            extent: extent
        )
        PreviewCanvasMetrics.store(extent.size)
        return image
    }

}

enum PreviewCanvasMetrics {
    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var size: CGSize?
    }
    private static let box = Box()

    static func store(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        box.lock.lock(); box.size = size; box.lock.unlock()
    }

    static var latestSize: CGSize? {
        box.lock.lock(); defer { box.lock.unlock() }
        return box.size
    }
}

