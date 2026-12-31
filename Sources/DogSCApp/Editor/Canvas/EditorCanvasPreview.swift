import AppKit
import AVKit
import Combine
import QuartzCore
import RecorderCore
import SwiftUI

enum OverlayResizeCorner: String, CaseIterable, Identifiable {
    case topLeft
    case topRight
    case bottomRight
    case bottomLeft

    var id: String { rawValue }
    var xSign: Double { self == .topLeft || self == .bottomLeft ? -1 : 1 }
    var ySign: Double { self == .topLeft || self == .topRight ? -1 : 1 }
}

struct StickerResizeGestureOrigin {
    let id: UUID
    let width: Double
    let center: CGPoint
    let handle: CGPoint
    let handleRadius: CGFloat
}

struct StickerRotationHandleGeometry {
    let anchor: CGPoint
    let handle: CGPoint
}

private struct CanvasRenderedFrame {
    let playbackTime: TimeInterval
    let layout: CanvasPreviewLayout
}

private struct CanvasSceneWallpaperTaskID: Equatable {
    let sources: [BackgroundSource]
    let isEditorActive: Bool
}

private struct CanvasWallpaperTaskID: Equatable {
    let source: BackgroundSource
    let isEditorActive: Bool
}

/// The editor needs poster sizes for hit testing. The native renderer samples
/// each playing image independently from ImageMediaFrameCache, including GIFs.
struct CanvasStickerImageRequest: Equatable {
    let visible: [String]
    let upcoming: [String]

    init(scene: FrameScene?, prewarm: [FrameRenderPlan]) {
        var seen = Set<String>()
        visible = (scene?.stickers ?? []).compactMap {
            seen.insert($0.relativePath).inserted ? $0.relativePath : nil
        }
        var next: [String] = []
        // Bound speculative pixels independently of the number of layers
        // in a future scene. Never limit the layers being edited right now.
        outer: for plan in prewarm {
            for sticker in plan.scene.stickers where seen.insert(sticker.relativePath).inserted {
                next.append(sticker.relativePath)
                if next.count == 2 { break outer }
            }
        }
        upcoming = next
    }
}

/// Owns the per-canvas runtime caches behind a single `@StateObject` so parent
/// `EditorView.body` redraws never allocate and discard 5 heavy cache/track
/// objects inside `CanvasPreview.init`.
@MainActor
final class CanvasPreviewRuntimeCaches: ObservableObject {
    let playbackTrackCache: EditorCanvasPlaybackTrackCache
    let aspectCache = EditorCanvasAspectCache()
    let playbackPlanCache = EditorCanvasPlaybackPlanCache()
    let effectPrewarmPlanCache = EditorCanvasEffectPrewarmPlanCache()
    let cropSourceFrameCache = EditorCanvasCropSourceFrameCache()
    /// Reuses one Core Image context for all direct-manipulation snapshots in
    /// this editor session. The renderer is released with the canvas instead
    /// of leaving a process-wide GPU cache behind after the project closes.
    let dragPreviewRenderer = EditorCanvasDragPreviewRenderer()

    init(project: RecorderProject) {
        self.playbackTrackCache = EditorCanvasPlaybackTrackCache(project: project)
    }
}

struct CanvasPreview: View {
    @Environment(\.displayScale) var displayScale
    @Environment(\.editorIsActive) var isEditorActive
    @Environment(\.accessibilityReduceMotion) var reducesMotion
    @State private var sleepPresentation = EditorCanvasSleepPresentation()
    @State private var loadedWallpaperSource: BackgroundSource?
    let editorStore: EditorStore
    let mediaSession: EditorMediaSession
    let playbackController: EditorPlaybackController
    @ObservedObject var motionElementEditor = MotionElementEditor.shared
    private let frameClock: EditorPlaybackFrameClock
    @ObservedObject private var visualPreviewChannel: EditorPreviewChannel
    private let baseRenderProject: RecorderProject
    var renderProject: RecorderProject {
        _ = visualPreviewChannel.generation
        var result = editorStore.timelinePreview.project(for: editorStore.interaction?.id) ?? baseRenderProject
        if let transientAspectRatio, !isCropping {
            result.canvas.aspectRatio = .custom
            result.canvas.customAspectRatio = .init(width: Double(transientAspectRatio), height: 1)
        }
        return result
    }
    /// Non-nil only while the stage morphs between two aspect ratios: the
    /// preview renders `renderProject` with this transient custom ratio.
    /// Preview-only; the project and undo history never see it.
    let transientAspectRatio: CGFloat?
    @Binding var previewResolutionMode: EditorPreviewResolutionMode
    let isCropping: Bool
    /// Export thumbnails contain project pixels, never editor selection chrome.
    let showsEditingControls: Bool
    /// PRE-033: 时间线分栏拖动进行中。拖动期间预览栅格保持拖动起始尺寸
    /// 冻结，视图本身实时跟随新区域拉伸既有 drawable，松手后一次性按最终
    /// 尺寸重评估——避免每个拖动 tick 都全尺寸重渲染并抖动 drawable 池。
    let isSplitterResizing: Bool
    @Binding var cropDraft: NormalizedCrop
    let wallpaperURLResolver: EditorSessionContext.WallpaperURLResolver
    let assetRootURL: URL?
    let projectAssetURLResolver: EditorSessionContext.ProjectAssetURLResolver
    let onCanvasFocused: () -> Void
    let onBackgroundSelected: () -> Void
    let onKeyboardSelected: () -> Void
    let onError: (String) -> Void
    @State var resolvedSceneWallpapers: [String: EditorSceneWallpaper] = [:]
    @State var resolvedWallpaperImage: NSImage?
    @State var resolvedWallpaperVideoURL: URL?
    @State var resolvedStickerImages: [String: NSImage] = [:]
    @State var quickEditorMeasuredWidths: [String: CGFloat] = [:]
    @StateObject private var runtimeCaches: CanvasPreviewRuntimeCaches
    var aspectCache: EditorCanvasAspectCache { runtimeCaches.aspectCache }
    var playbackTrackCache: EditorCanvasPlaybackTrackCache { runtimeCaches.playbackTrackCache }
    var playbackPlanCache: EditorCanvasPlaybackPlanCache { runtimeCaches.playbackPlanCache }
    var effectPrewarmPlanCache: EditorCanvasEffectPrewarmPlanCache { runtimeCaches.effectPrewarmPlanCache }
    var cropSourceFrameCache: EditorCanvasCropSourceFrameCache { runtimeCaches.cropSourceFrameCache }
    var dragPreviewRenderer: EditorCanvasDragPreviewRenderer { runtimeCaches.dragPreviewRenderer }
    @State var screenDragOrigin: NormalizedPoint?
    @State var screenDragScope: EditorCanvasEditScope?
    @State var screenScaleOrigin: Double?
    @State var screenScaleScope: EditorCanvasEditScope?
    /// Active selection and starting scale being pinched via trackpad on the monitor.
    @State var canvasPinchSelection: EditorSelection?
    @State var canvasPinchOriginScale: Double?
    /// The 3D gizmo's drag: the screen-motion clip and its pose at press.
    @State var screenTiltOrigin: (id: UUID, x: Double, y: Double)?
    @State var screenRotationOrigin: CanvasRotationOrigin?
    @State var screenResizeAxis: CGSize?
    @GestureState var motionAnchorHeld = false
    @State var motionAnchorDrag: CanvasMotionAnchorDrag?
    @State var hoveredMotionAnchor: EditorSelection?
    @State var cameraDragOrigin: NormalizedPoint?
    @State var cameraDragScope: EditorCanvasEditScope?
    @State var cameraSizeOrigin: Double?
    @State var cameraSizeScope: EditorCanvasEditScope?
    /// Double-clicking the camera on the monitor enters direct mask-framing
    /// mode (drag pans `contentPosition`, pinch zooms `contentScale`).
    @State var cameraFramingDragOrigin: NormalizedPoint?
    @State var lastCameraTapTime: TimeInterval = 0
    @State var lastTitleTap: (target: MotionElementTarget, time: TimeInterval, point: CGPoint)?

    var isCameraMaskFramingActive: Bool {
        get { editorStore.isCameraMaskFramingActive }
        nonmutating set { editorStore.isCameraMaskFramingActive = newValue }
    }
    /// 拖动摄像头期间：暂停帧摄像头图（已按黑边检测裁剪+镜像），由覆盖层即时绘制，
    /// 合成帧暂时不含摄像头层，消除滞后残影。
    @State var cameraDragPreviewImage: NSImage?
    /// 合成帧是否抑制摄像头层。松手时立即恢复合成（带摄像头重渲染），
    /// 覆盖图则保留到合成帧落地回报后再清，杜绝交接期“闪一帧透明”。
    @State var cameraCompositorSuppressed = false
    /// 拖动屏幕素材期间同理：覆盖层即时绘制屏幕内容。
    @State var screenDragPreviewImage: NSImage?
    @State var screenCompositorSuppressed = false
    /// 画布拖动吸附命中的参考线（归一化画布坐标），拖动结束时清空。
    @State var overlayAlignment = CanvasOverlayAlignment()
    @State var gapGuides: (CanvasOverlayAlignment.Axis, CanvasOverlayAlignment.Axis)?
    @State var canvasSnapGuideX: Double?
    @State var canvasSnapGuideY: Double?
    @State var overlayDragOrigin: NormalizedPoint?
    @State var overlayDragSelection: EditorSelection?
    @State var overlayPressPreviousSelection: EditorSelection?
    @State var mosaicDragOrigin: NormalizedOverlayRect?
    @State var mosaicResizeOrigin: NormalizedOverlayRect?
    @State var mosaicResizeCorner: OverlayResizeCorner?
    @State var stickerResizeOrigin: StickerResizeGestureOrigin?
    @State var stickerRotationOrigin: CanvasRotationOrigin?
    @State var overlayResizeSelection: EditorSelection?
    /// The canvas owns one hover identity across screen, camera and authored
    /// overlays. Keeping it here prevents every object type from inventing a
    /// slightly different hover state and transition.
    @State var hoveredCanvasSelection: EditorSelection?
    /// 分栏拖动起始时的画布点尺寸；nil 表示不在拖动中。
    @State var splitterResizeFrozenCanvasSize: CGSize?
    /// 非拖动状态下最近一次实际画布尺寸，供拖动起手时冻结。
    @State private var restCanvasSize: CGSize?

    init(
        editorStore: EditorStore,
        mediaSession: EditorMediaSession,
        playbackController: EditorPlaybackController,
        renderProject: RecorderProject,
        transientAspectRatio: CGFloat? = nil,
        previewResolutionMode: Binding<EditorPreviewResolutionMode>,
        isCropping: Bool,
        isSplitterResizing: Bool = false,
        showsEditingControls: Bool = true,
        cropDraft: Binding<NormalizedCrop>,
        wallpaperURLResolver: @escaping EditorSessionContext.WallpaperURLResolver,
        projectAssetURLResolver: @escaping EditorSessionContext.ProjectAssetURLResolver,
        assetRootURL: URL? = nil,
        onCanvasFocused: @escaping () -> Void = {},
        onBackgroundSelected: @escaping () -> Void = {},
        onKeyboardSelected: @escaping () -> Void = {},
        onError: @escaping (String) -> Void
    ) {
        self.editorStore = editorStore
        self.mediaSession = mediaSession
        self.playbackController = playbackController
        self.frameClock = playbackController.frameClock
        self.transientAspectRatio = transientAspectRatio
        self.baseRenderProject = renderProject
        _visualPreviewChannel = ObservedObject(wrappedValue: editorStore.timelinePreview.visualChannel)
        _previewResolutionMode = previewResolutionMode
        self.isCropping = isCropping
        self.isSplitterResizing = isSplitterResizing
        self.showsEditingControls = showsEditingControls
        _cropDraft = cropDraft
        self.wallpaperURLResolver = wallpaperURLResolver
        self.projectAssetURLResolver = projectAssetURLResolver
        self.assetRootURL = assetRootURL
        self.onCanvasFocused = onCanvasFocused
        self.onBackgroundSelected = onBackgroundSelected
        self.onKeyboardSelected = onKeyboardSelected
        self.onError = onError
        _runtimeCaches = StateObject(
            wrappedValue: CanvasPreviewRuntimeCaches(project: editorStore.previewProject)
        )
    }

    var project: RecorderProject { renderProject }
    var interactionSceneProject: RecorderProject {
        project.sceneProject(forSegmentID: project.timeline.recordingSegment(atOutputTime: playbackController.latestOutputTime)?.id)
    }

    var currentRecordingSourceID: UUID? {
        mediaSession.sourceID(at: playbackController.hoverPreviewTime ?? playbackController.outputTime)
    }
    var sourcePixelSize: CGSize {
        if isCropping { return editorStore.cropSession.sourceSize }
        return currentRecordingSourceID.flatMap { mediaSession.sourceDisplaySize(for: $0) } ?? mediaSession.primarySourceDisplaySize
    }

    var sourceAspectRatio: CGFloat {
        let safeHeight = max(sourcePixelSize.height, CGFloat(1))
        return max(sourcePixelSize.width / safeHeight, CGFloat(0.01))
    }

    var hasCameraTrack: Bool { currentRecordingSourceID.map { mediaSession.inventories(for: $0).camera.hasVideo } ?? false }

    var editScope: EditorCanvasEditScope {
        if case let .primarySegment(id) = editorStore.selection,
           id == directlyEditableInsertID {
            return .screen(.base)
        }
        return EditorCanvasEditScope(selection: editorStore.selection)
    }

    /// Stills and built-in titles have one visual surface. Other HTML pages
    /// keep their per-element editor, even when selected on the main track.
    var directlyEditableInsertID: UUID? {
        guard let segment = project.timeline.recordingSegment(atOutputTime: playbackController.latestOutputTime),
              let media = segment.media,
              media.imagePath != nil || (media.titleSceneID != nil && media.motionPath != nil) else { return nil }
        return segment.id
    }

    var cameraInteractionScope: EditorCanvasEditScope {
        if case .camera = editScope { return editScope }
        return .camera(.base)
    }

    var isScreenSelectionActive: Bool {
        if case .screen = editScope { return true }
        return false
    }

    private var liveSource: PreviewPlaybackSource? {
        guard var source = playbackController.previewPlaybackSource else { return nil }
        if isCropping || transientAspectRatio != nil { source.timelinePreview = nil }
        if let pass = playbackController.playbackPreparation,
           pass.revision == editorStore.exportRevision, pass.timing == mediaSession.cameraTimingRevision,
           pass.generation == source.generation, pass.discontinuity == source.discontinuityID,
           !isCropping, !editorStore.comparesScreenEffects, transientAspectRatio == nil, editorStore.interaction == nil {
            source.preparation = pass
        }
        return source
    }

    var body: some View {
        // Subscribe this view (and ONLY this view) to paused/hover/scrub/seek
        // frame arrivals and live transport handoff via Swift `@Observable`.
        let _ = frameClock.revision
        let playbackSource = liveSource
        GeometryReader { geometry in
                let liveCanvasSize = fittedCanvasSize(in: geometry.size)
                // PRE-033: 分栏拖动期间，场景求值与 Metal 栅格冻结在拖动起始
                // 尺寸（CAMetalLayer 自动把既有 drawable 拉伸进新视图边界，
                // 短暂的等比软化远好于每 tick 全尺寸重渲染的闪烁）；视图框
                // 架与定位仍用实时尺寸，松手后一次重评估恢复清晰。
                let rasterCanvasSize = splitterResizeFrozenCanvasSize ?? liveCanvasSize
                // Playback frames are pulled inside SharedRenderedPreviewNSView
                // without publishing SwiftUI state. This snapshot is only for
                // paused editing geometry and static interaction overlays.
                // EDT-030: 时间线悬浮预览激活时画布改看所指帧；播放头、
                // 时间码与总览仍钉在 outputTime 上。
                let activeTick = playbackController.hoverRenderTick
                    ?? playbackController.stationaryRenderTick
                let renderedFrame = makeRenderedFrame(
                    canvasSize: rasterCanvasSize,
                    activeTick: activeTick
                )
                // A shape morph re-evaluates every display frame; prewarming
                // and plan caching for a ratio that lives 16 ms would only
                // compete with the visible frame.
                let isMorphing = transientAspectRatio != nil
                let suppressPrewarm = isMorphing || isSplitterResizing
                let effectPrewarmPlans = isEditorActive && !suppressPrewarm ? makeEffectPrewarmPlans(for: renderedFrame) : []
                let playbackPlanCacheHandle: EditorCanvasPlaybackPlanCache.Handle? =
                    (isMorphing || (isSplitterResizing && !playbackController.isPlaying))
                    ? nil
                    : renderedFrame.flatMap {
                        playbackPlanCache.prepare(
                            around: playbackController.outputTime,
                            using: $0.layout.playbackEvaluation,
                            isPlaying: playbackController.isPlaying,
                            isInteracting: editorStore.interaction != nil || !isEditorActive || suppressPrewarm
                        )
                    }

                let imageRequest = CanvasStickerImageRequest(
                    scene: isEditorActive && !isCropping ? renderedFrame?.layout.frameScene : nil,
                    prewarm: effectPrewarmPlans
                )
                canvasContent(
                    liveCanvasSize: liveCanvasSize,
                    rasterCanvasSize: rasterCanvasSize,
                    activeTick: activeTick,
                    renderedFrame: renderedFrame,
                    effectPrewarmPlans: effectPrewarmPlans,
                    playbackPlanCacheHandle: playbackPlanCacheHandle,
                    playbackSource: playbackSource
                )
                .frame(width: liveCanvasSize.width, height: liveCanvasSize.height)
                .task(id: imageRequest) { await loadStickerImages(imageRequest) }
                .background {
                    if showsEditingControls, !isCropping {
                        EditorCanvasPinchBridge(
                            isEnabled: !isCropping && showsEditingControls,
                            onMagnify: handleCanvasPinch
                        )
                        .allowsHitTesting(false)
                    }
                }
                .onChange(of: editorStore.selection) { _, selection in
                    switch selection {
                    case .camera, .cameraMotion:
                        break
                    default:
                        isCameraMaskFramingActive = false
                        cameraFramingDragOrigin = nil
                    }
                }
                .onChange(of: playbackController.isPlaying) { _, playing in
                    if playing {
                        isCameraMaskFramingActive = false
                        cameraFramingDragOrigin = nil
                    }
                }
                .onExitCommand {
                    let editingInk = editorStore.interaction?.selection == editorStore.selection
                        && editorStore.project.timeline.stickerClips.contains {
                            $0.design?.inkKind != nil && editorStore.selection == .sticker($0.id)
                        }
                    if activeAnchorDrag != nil || editingInk {
                        editorStore.cancelInteraction()
                    } else if isCameraMaskFramingActive {
                        isCameraMaskFramingActive = false
                        cameraFramingDragOrigin = nil
                    }
                }
                // A projected/zoomed object's transparent hit shape may extend
                // beyond the monitor even when its pixels are clipped below.
                .contentShape(Rectangle())
                .overlay {
                    // While the window is in the background the live picture
                    // is retired to save power. The cover is a calm resting
                    // plate with one quiet note, not a grey veil.
                    EditorCanvasRestingCover(
                        image: sleepPresentation.isPresenting ? playbackController.pausedScreenImage : nil
                    )
                        .opacity(sleepPresentation.opacity)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isCropping ? Color.clear : EditorTheme.chrome(0.08), lineWidth: 0.5))
                .overlay {
                    // Editing chrome belongs to the workspace, not the
                    // rendered monitor's pixel crop (especially in portrait).
                    if showsEditingControls && !isCropping && !isSplitterResizing
                        && isEditorActive && !isDirectCanvasManipulation,
                       let renderedFrame,
                       CanvasPreviewInteractionPolicy.showsEditingOverlays(
                        isPlaying: playbackController.isPlaying
                       ) {
                        overlayQuickEditor(
                            scene: renderedFrame.layout.frameScene,
                            canvasSize: rasterCanvasSize,
                            availableSize: geometry.size,
                            time: renderedFrame.playbackTime
                        )
                        .frame(width: liveCanvasSize.width, height: liveCanvasSize.height)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if showsEditingControls && !isCropping {
                        RecordingSourceCanvasBadge(project: project, mediaSession: mediaSession,
                            playback: playbackController,
                            rename: editorStore.renameRecordingSource).padding(10)
                    }
                }
                .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                .onChange(of: liveCanvasSize, initial: true) { _, newSize in
                    // 持续跟踪最新实际尺寸（含拖动期间的逐 tick 值）；拖动
                    // 起手时的冻结基准从中读取，松手后下一次拖动才能拿到
                    // 已经更新过的起点。
                    restCanvasSize = newSize
                }
                .onChange(of: isSplitterResizing) { _, resizing in
                    splitterResizeFrozenCanvasSize = resizing ? restCanvasSize : nil
                }
        }
        .task(id: CanvasSceneWallpaperTaskID(sources: project.sceneBackgroundSources, isEditorActive: isEditorActive)) {
            if isEditorActive { await loadSceneWallpapers() }
        }
        .task(id: CanvasWallpaperTaskID(source: project.canvas.backgroundSource, isEditorActive: isEditorActive)) {
            let source = project.canvas.backgroundSource
            guard isEditorActive, loadedWallpaperSource != source else { return }
            guard let url = wallpaperURLResolver(source) else {
                resolvedWallpaperImage = nil
                resolvedWallpaperVideoURL = nil
                loadedWallpaperSource = source
                return
            }
            if source.isVideo {
                // Start preparing the movie immediately, while the selected
                // tile's cached first frame acts as a zero-wait poster. The
                // first live movie pixel replaces it inside the shared
                // renderer instead of exposing the old background or black.
                resolvedWallpaperImage = SystemWallpaperThumbnailLoader.cachedImage(
                    at: url
                )
                resolvedWallpaperVideoURL = url
                if resolvedWallpaperImage == nil {
                    let poster = await SystemWallpaperThumbnailLoader.image(
                        at: url,
                        isVideo: true
                    )
                    guard !Task.isCancelled else { return }
                    resolvedWallpaperImage = poster
                }
                loadedWallpaperSource = source
                return
            }

            resolvedWallpaperVideoURL = nil
            if case .systemImage = source {
                // System HEIC files are commonly 5K/6K and materially slower
                // to decode than bundled JPEGs. Reuse the visible tile now and
                // refine it with the original pixels in the background.
                if let poster = SystemWallpaperThumbnailLoader.cachedImage(at: url) {
                    resolvedWallpaperImage = poster
                } else if let poster = await SystemWallpaperThumbnailLoader.image(
                    at: url,
                    isVideo: false
                ) {
                    guard !Task.isCancelled else { return }
                    resolvedWallpaperImage = poster
                }
            }
            let image = await WallpaperFullImageLoader.image(at: url)
            guard !Task.isCancelled else { return }
            resolvedWallpaperImage = image
            loadedWallpaperSource = source
        }
        .onChange(of: playbackController.isPlaying) { _, isPlaying in
            if isPlaying {
                hoveredCanvasSelection = nil
            }
        }
        .onChange(of: elementEditingTarget, initial: true) { _, target in
            if let target { motionElementEditor.begin(target) } else { motionElementEditor.end() }
        }
        .onChange(of: editorStore.interaction?.selection) { _, selection in
            if let active = directCanvasManipulationSelection, selection != active {
                // The transform operates on the screen, but the draft remains
                // owned by the selected title/still. Keep its mouse-down origin.
                if active == .screen, case let .primarySegment(id) = selection, id == directlyEditableInsertID { return }
                clearCanvasManipulationPresentation()
            }
        }
        // The handle can disappear before mouse-up when the selection
        // changes. The monitor still owns the gesture's cancellation.
        .onChange(of: editorStore.interaction?.id) { _, id in
            if let drag = motionAnchorDrag, drag.interactionID != id {
                canvasSnapGuideX = nil
                canvasSnapGuideY = nil
            }
        }
        .onChange(of: motionAnchorHeld) { _, held in
            guard !held, motionAnchorDrag != nil else { return }
            if activeAnchorDrag != nil { editorStore.cancelInteraction() }
            motionAnchorDrag = nil
        }
        .onChange(of: isEditorActive) { _, active in
            if !active { playbackPlanCache.invalidate() }
        }
        .onDisappear {
            playbackPlanCache.invalidate()
            sleepPresentation.invalidate()
        }
    }

    private func loadStickerImages(_ request: CanvasStickerImageRequest) async {
        let wanted = Set(request.visible + request.upcoming)
        var images = resolvedStickerImages.filter { wanted.contains($0.key) }
        // Publish the visible batch without waiting for speculative work.
        for (paths, priority) in [(request.visible, TaskPriority.userInitiated), (request.upcoming, .utility)] {
            for path in paths where images[path] == nil {
                guard !Task.isCancelled else { return }
                guard let url = projectAssetURLResolver(path) else { continue }
                let decode = Task.detached(priority: priority) { () -> CGImage? in
                    guard !Task.isCancelled else { return nil }
                    let cache = ImageMediaFrameCache.shared
                    guard let image = cache.frame(at: url, time: 0) else { return nil }
                    // EXIF rotations can produce a transformed CIImage with no backing CGImage.
                    return image.cgImage ?? cache.cgImage(at: url, time: 0)
                }
                let poster = await withTaskCancellationHandler {
                    await decode.value
                } onCancel: {
                    decode.cancel()
                }
                if let poster { images[path] = NSImage(cgImage: poster, size: .zero) }
            }
            guard !Task.isCancelled else { return }
            if resolvedStickerImages != images { resolvedStickerImages = images }
        }
    }

    @ViewBuilder
    private func canvasContent(
        liveCanvasSize: CGSize,
        rasterCanvasSize: CGSize,
        activeTick: EditorPlaybackRenderTick?,
        renderedFrame: CanvasRenderedFrame?,
        effectPrewarmPlans: [FrameRenderPlan],
        playbackPlanCacheHandle: EditorCanvasPlaybackPlanCache.Handle?,
        playbackSource: PreviewPlaybackSource?
    ) -> some View {
        ZStack {
            // This opaque, static plate survives Metal/decoder retirement.
            // Sleep never exposes the workspace grid through the monitor.
            EditorCanvasRestingCover(showsNote: false)
                .contentShape(Rectangle())
                .onTapGesture { point in
                    if let renderedFrame, selectPlayingKeyboardHint(at: point,
                        layout: renderedFrame.layout, canvasSize: liveCanvasSize) { return }
                    focusCanvas()
                }
                .accessibilityLabel(appLocalized("背景"))
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { focusCanvas() }

            monitorSurface(canvasSize: liveCanvasSize, activeTick: activeTick,
                renderedFrame: renderedFrame, effectPrewarmPlans: effectPrewarmPlans,
                playbackPlanCacheHandle: playbackPlanCacheHandle,
                playbackSource: playbackSource)
                .allowsHitTesting(false)

            if showsEditingControls && isCropping {
                if !editorStore.cropSession.isPreviewing {
                    cropEditor(canvasSize: liveCanvasSize)
                        .transition(.opacity)
                }
            } else if showsEditingControls, let renderedFrame {
                if !isSplitterResizing && isEditorActive {
                    canvasEditingOverlays(renderedFrame: renderedFrame,
                        canvasSize: rasterCanvasSize, activeTick: activeTick)
                }
                if isEditorActive {
                    canvasManipulationFeedback(canvasSize: liveCanvasSize, screen: renderedFrame.layout.frameScene.screen)
                        .zIndex(300)
                }
            }
        }
    }

    @ViewBuilder
    private func monitorSurface(canvasSize: CGSize, activeTick: EditorPlaybackRenderTick?,
        renderedFrame: CanvasRenderedFrame?, effectPrewarmPlans: [FrameRenderPlan],
        playbackPlanCacheHandle: EditorCanvasPlaybackPlanCache.Handle?,
        playbackSource: PreviewPlaybackSource?) -> some View {
        let sourceSize = isCropping ? cropSourceSize(for: canvasSize) : canvasSize
        let viewport = EditorCropViewport(
            box: isCropping && editorStore.cropSession.isPreviewing ? cropDraft : nil,
            source: sourceSize)
        let cropFrame: SharedPreviewPlaybackFrame? = isCropping ? cropSourceFrameCache.frame(
            normalizedProject: cropSourceProject(), size: sourceSize, sourceAspect: sourceAspectRatio,
            time: playbackController.latestOutputTime
        ) { cropSourceFrame(project: cropSourceProject(), size: sourceSize, sourceAspect: sourceAspectRatio) } : nil
        if let plan = cropFrame?.renderPlan ?? renderedFrame?.layout.renderPlan,
           let scene = cropFrame?.semanticScene ?? renderedFrame?.layout.rasterFrameScene {
            let normalProvider = renderedFrame.map {
                makePlaybackFrameProvider(evaluation: $0.layout.playbackEvaluation,
                                          cacheHandle: playbackPlanCacheHandle)
            }
            let provider: SharedPreviewPlaybackFrameProvider = { tick in
                if let cropFrame { return cropFrame }
                return normalProvider?(tick) ?? SharedPreviewPlaybackFrame(renderPlan: plan, semanticScene: scene)
            }
            SharedRenderedPreviewView(
                presentationMode: isCropping ? 1 : 0,
                holdsDisplayedFrame: playbackController.awaitsPictureEdit(
                    editorStore.project.timeline.sourceSequence, canvasGeneration: mediaSession.prepared?.generation),
                awaitingCameraFrame: playbackController.frameClock.isDecodingCamera,
                assetRootURL: assetRootURL,
                motionStarts: project.timeline.animationClips.map {
                    PreviewMotionStart(time: $0.timing.startTime, overlayID: $0.id,
                        localEnd: max(0, $0.timeOffset) + $0.timing.duration * $0.playbackRate)
                }
                    + (renderedFrame?.layout.playbackEvaluation.primaryPlan?.slices.compactMap { slice in
                        slice.media?.motionPath == nil ? nil : PreviewMotionStart(time: slice.outputStart,
                            segmentID: slice.segmentID, localEnd: slice.sourceStart + slice.duration * slice.sourceTimeScale)
                    } ?? []),
                overlayIndex: isCropping ? nil : renderedFrame?.layout.playbackEvaluation.overlayIndex,
                screenOutput: playbackController.endpoints?.screenOutput,
                cameraOutput: playbackController.endpoints?.cameraOutput,
                renderTick: activeTick,
                renderPlan: plan, semanticScene: scene,
                effectPrewarmPlans: isCropping ? [] : effectPrewarmPlans,
                pausedScreenImage: playbackController.pausedScreenSegmentID == activeTick?.sourceFrame?.screenSlice?.segmentID
                    ? playbackController.pausedScreenImage : nil,
                pausedCameraImage: playbackController.pausedCameraSourceID == activeTick?.sourceFrame?.cameraSlice?.sourceID
                    ? playbackController.pausedCameraImage : nil,
                wallpaperImage: isCropping ? nil : resolvedWallpaperImage,
                wallpaperVideoURL: isCropping ? nil : resolvedWallpaperVideoURL,
                sceneWallpapers: isCropping ? [:] : resolvedSceneWallpapers,
                defaultWallpaperKey: project.canvas.backgroundSource.sceneResourceKey,
                stickerImages: isCropping ? [:] : resolvedStickerImages,
                suppressCameraContent: isCropping || cameraCompositorSuppressed,
                suppressScreenContent: !isCropping && screenCompositorSuppressed,
                playbackController: playbackController,
                playbackSource: playbackSource,
                playbackFrameProvider: provider,
                onCameraContentApplied: clearCameraDragPreviewIfIdle,
                onScreenContentApplied: clearScreenDragPreviewIfIdle,
                onSleepCoverChanged: { covered, completion in
                    sleepPresentation.setCovered(covered, reducesMotion: reducesMotion,
                        completion: completion)
                }
            )
            .frame(width: sourceSize.width, height: sourceSize.height)
            .overlay {
                if isCropping, let image = playbackController.cropStill(for: editorStore.cropSession.segmentID) {
                    Image(nsImage: image).resizable().accessibilityHidden(true)
                }
            }
            .scaleEffect(viewport.scale)
            .offset(viewport.translation)
            .frame(width: viewport.size.width, height: viewport.size.height)
            .clipped()
            .frame(width: canvasSize.width, height: canvasSize.height)
        }
    }

    private func focusCanvas() {
        guard showsEditingControls, !isCropping, !isSplitterResizing, isEditorActive else { return }
        onCanvasFocused()
        editorStore.selection = .canvas
        onBackgroundSelected()
    }

    @ViewBuilder
    private func canvasEditingOverlays(
        renderedFrame: CanvasRenderedFrame,
        canvasSize: CGSize,
        activeTick: EditorPlaybackRenderTick?
    ) -> some View {
        let layout = renderedFrame.layout
        let showsEditingOverlays = CanvasPreviewInteractionPolicy.showsEditingOverlays(
            isPlaying: playbackController.isPlaying
        )

        let layers = layout.frameScene.layerOrder
        if layers.contains(.screen) {
            screenSelectionTarget(layout: layout, canvasSize: canvasSize)
                .accessibilityHidden(isScreenSelectionActive)
        }

        // EDT-073: a main-track HTML motion's elements sit where its picture
        // does — above the screen target, below every overlay, subtitle and
        // the camera — so those stay clickable on top of it.
        if showsEditingOverlays, case .mainTrack = motionElementEditor.target {
            motionElementLayer(layout: layout, canvasSize: canvasSize)
        }

        if showsEditingOverlays, layers.contains(.screen),
           case .screen = editScope,
           let contentPosition = editScope.position(in: interactionSceneProject),
           let contentScale = editScope.scale(in: interactionSceneProject) {
            screenInteractionOverlay(
                scene: layout.frameScene.screen,
                canvasSize: canvasSize,
                contentPosition: contentPosition,
                contentScale: contentScale,
                scope: editScope
            )
            .transaction { $0.animation = nil }
        }

        if showsEditingOverlays {
            mosaicSelectionTargets(
                scene: layout.frameScene,
                canvasSize: canvasSize,
                time: renderedFrame.playbackTime
            )
            // Selection chrome stays above the camera's hit surface when the
            // two overlap; this does not change their rendered pixel order.
            .zIndex({
                if case .mosaic = editorStore.selection { return 150.0 }
                return 0.0
            }())
        }

        if showsEditingOverlays {
            frontOverlaySelectionTargets(
                scene: layout.frameScene,
                canvasSize: canvasSize) {
                cameraTarget(in: layout.frameScene, canvasSize: canvasSize, activeTick: activeTick, scope: cameraInteractionScope)
                    .zIndex(layout.frameScene.cameraHitLayer)
            }
            .zIndex({
                if case .sticker = editorStore.selection { return 150.0 }
                // Match the hit order to a camera rendered directly on the background.
                return layers.prefix(2).elementsEqual([.background, .camera]) ? 1.0 : 0.0
            }())
        }

        if showsEditingOverlays, let target = CanvasKeyboardHintTarget(
            scene: layout.rasterFrameScene, canvasSize: canvasSize, evaluation: layout.playbackEvaluation
        ) {
            let selection = EditorSelection.keyboard(target.id)
            CanvasKeyboardHintOverlay(target: target, chrome: canvasObjectChrome(for: selection),
                select: { selectKeyboardHint(target) },
                hover: { updateCanvasHover(selection, hovering: $0) })
                .zIndex(200)
        }

        if showsEditingOverlays, case let .animation(id) = editorStore.selection,
           let selected = layout.frameScene.animations.first(where: { $0.id == id }) {
            animationHandles(selected, canvasSize: canvasSize).zIndex(240)
        }

        if showsEditingOverlays, case .overlay = motionElementEditor.target {
            motionElementLayer(layout: layout, canvasSize: canvasSize)
                .zIndex(160)
        }

        if showsEditingOverlays,
           layers.contains(.screen),
           case let .zoom(id) = editorStore.selection,
           let clip = project.zoomAnimations.first(where: { $0.id == id }),
           clip.target == .recording {
            motionAnchorGizmo(.zoom(clip), scene: layout.frameScene.screen, canvasSize: canvasSize)
                .id(id).zIndex(250)
        }
    }

    @ViewBuilder
    private func motionElementLayer(layout: CanvasPreviewLayout, canvasSize: CGSize) -> some View {
        if let target = motionElementEditor.target,
           let placement = MotionElementPlacement.resolve(target, scene: layout.frameScene, canvasSize: canvasSize) {
            MotionElementEditingLayer(editorStore: editorStore, editor: motionElementEditor, placement: placement,
                                      canvasSize: canvasSize, accent: EditorTheme.accent)
        }
    }

    /// Whose elements are pickable on the canvas right now (EDT-073).
    var elementEditingTarget: MotionElementTarget? {
        guard !playbackController.isPlaying, !isCropping else { return nil }
        if case let .animation(id) = editorStore.selection,
           let clip = editorStore.project.timeline.animationClips.first(where: { $0.id == id }),
           clip.titleSceneID == nil, HTMLMotion.isHTMLMotion(clip.sourcePath), clip.timing.contains(playbackController.outputTime) {
            return .overlay(id)
        }
        // Built-in titles are a single canvas. Their named fields are edited
        // in the title inspector rather than as arbitrary HTML elements.
        guard let id = insertedMotionSegmentID(),
              editorStore.project.timeline.recordingSegment(id: id)?.media?.titleSceneID == nil else { return nil }
        return .mainTrack(id)
    }

    /// The main-track segment under the playhead, when it plays an HTML motion.
    func insertedMotionSegmentID() -> UUID? {
        guard case let .edited(segments) = editorStore.project.timeline.sourceSequence else { return nil }
        let time = playbackController.outputTime
        var start: TimeInterval = 0
        for segment in segments {
            let end = start + segment.outputDuration
            if time >= start, time < end { return segment.media?.motionPath != nil ? segment.id : nil }
            start = end
        }
        return nil
    }

    func titleTap(_ target: MotionElementTarget, at point: CGPoint) {
        guard target.titlePath(in: editorStore.project.timeline) != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let twice = lastTitleTap.map { $0.target == target && now - $0.time <= NSEvent.doubleClickInterval
            && hypot($0.point.x - point.x, $0.point.y - point.y) <= 4 } ?? false
        if twice || NSApp.currentEvent?.clickCount == 2 {
            lastTitleTap = nil
            editorStore.editTitle(target, text: true)
        } else {
            lastTitleTap = (target, now, point)
        }
    }

    func screenSelectionTarget(
        layout: CanvasPreviewLayout,
        canvasSize: CGSize
    ) -> some View {
        let selection = EditorSelection.screen
        let shape = ProjectedScreenShape(quad: layout.frameScene.screen.projectedQuad)
        let chrome = isScreenSelectionActive
            ? CanvasObjectInteractionChrome(phase: .idle)
            : canvasObjectChrome(for: selection, isSelected: false)
        return shape
        .fill(chrome.fillColor)
        .contentShape(shape)
        .shadow(color: chrome.glowColor, radius: chrome.glowRadius)
                .animation(SpringMotion.fade, value: chrome.phase)
        .frame(width: canvasSize.width, height: canvasSize.height)
        .onTapGesture { point in
            if selectPlayingKeyboardHint(at: point, layout: layout, canvasSize: canvasSize) { return }
            onCanvasFocused()
            // EDT-073: inside a main-track HTML motion the picture is that
            // clip, not the recording.
            editorStore.selection = (directlyEditableInsertID ?? insertedMotionSegmentID())
                .map { .primarySegment($0) } ?? selection
            if let id = directlyEditableInsertID { titleTap(.mainTrack(id), at: point) }
        }
        .onHover {
            updateCanvasHover(selection, hovering: $0)
        }
        .accessibilityLabel("屏幕素材")
        .accessibilityHint("点击以选择屏幕")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            editorStore.selection = (directlyEditableInsertID ?? insertedMotionSegmentID())
                .map { .primarySegment($0) } ?? selection
        }
    }


    private func clearCameraDragPreviewIfIdle() {
        // 合成帧已带着摄像头内容落地，覆盖图可以退出了。
        guard cameraDragOrigin == nil else { return }
        guard cameraSizeOrigin == nil else { return }
        cameraDragPreviewImage = nil
    }

    private func clearScreenDragPreviewIfIdle() {
        guard screenDragOrigin == nil else { return }
        guard screenScaleOrigin == nil else { return }
        screenDragPreviewImage = nil
    }

    private func makePlaybackFrameProvider(
        evaluation: CanvasPlaybackEvaluationContext,
        cacheHandle: EditorCanvasPlaybackPlanCache.Handle?
    ) -> SharedPreviewPlaybackFrameProvider {
        let frames = playbackPlanCache.snapshot(handle: cacheHandle)
        return { tick in
            let index = Int((max(tick.outputTime, 0) * Double(PreviewAnimationCadence.framesPerSecond)).rounded())
            if let cached = frames[index] {
                return evaluation.refreshingCursor(in: cached, at: tick.outputTime)
            }
            return evaluation.playbackFrame(at: tick.outputTime)
        }
    }

    private func makeRenderedFrame(
        canvasSize: CGSize,
        activeTick: EditorPlaybackRenderTick?
    ) -> CanvasRenderedFrame? {
        // Crop mode owns a separate, deliberately flat source-only renderer.
        guard !isCropping else { return nil }
        let playbackTracks = playbackTrackCache.tracks(for: project, outputDuration: mediaSession.outputDuration)
        let playbackTime = interactionPreviewTime()
            ?? activeTick?.outputTime
            ?? playbackController.outputTime
        let layout = previewLayout(
            canvasSize: canvasSize,
            playbackTime: playbackTime,
            tracks: playbackTracks
        )
        return CanvasRenderedFrame(playbackTime: playbackTime, layout: layout)
    }

    /// Returns an override preview time only when the current playhead has not
    /// reached the clip's settled hold window. Keeping the exact playhead time
    /// while settled avoids jumping across a later segment cut (e.g. changing
    /// another segment's camera shape) when dragging sliders or handles.
    nonisolated static func settledInteractionPreviewTime(
        playhead: TimeInterval,
        startTime: TimeInterval,
        settledStart: TimeInterval,
        endTime: TimeInterval
    ) -> TimeInterval? {
        let safeEnd = max(startTime, endTime.nextDown)
        let clampedSettledStart = min(max(settledStart, startTime), safeEnd)
        if playhead >= clampedSettledStart && playhead < endTime {
            return nil
        }
        return clampedSettledStart
    }

    private func interactionPreviewTime() -> TimeInterval? {
        guard !playbackController.scrubIsActive, playbackController.hoverPreviewTime == nil,
              let selection = editorStore.interaction?.selection else { return nil }
        let current = playbackController.outputTime
        switch selection {
        case let .zoom(id):
            guard showsEditingControls, !playbackController.isPlaying,
                  let clip = project.timeline.zoomClips.first(where: { $0.id == id }),
                  clip.origin == .manual, clip.target == .recording else { return nil }
            if clip.paceMode == .pullBack {
                let peak = clip.startTime + clip.pullBackLead
                return current >= peak && current < peak + (clip.endTime - peak) * 0.8 ? nil : peak
            }
            let settledStart: TimeInterval = clip.paceMode == .slowPush
                ? (current >= clip.startTime + clip.duration * 0.2 && current < clip.endTime
                    ? current : clip.endTime)
                : clip.startTime + min(max(clip.enterDuration, 0), clip.duration)
            return Self.settledInteractionPreviewTime(
                playhead: current,
                startTime: clip.startTime,
                settledStart: settledStart,
                endTime: clip.endTime
            )
        case let .cameraMotion(id):
            guard let clip = project.timeline.cameraMotionClips.first(where: { $0.id == id }) else {
                return nil
            }
            let leadIn = min(max(clip.timing.leadInDuration, 0), clip.timing.duration)
            return Self.settledInteractionPreviewTime(
                playhead: current,
                startTime: clip.timing.startTime,
                settledStart: clip.timing.startTime + leadIn,
                endTime: clip.timing.endTime
            )
        case let .screenMotion(id):
            guard let clip = project.timeline.screenMotionClips.first(where: { $0.id == id }) else {
                return nil
            }
            let settledStart: TimeInterval = clip.paceMode == .slowPush
                ? (current >= clip.timing.startTime + clip.timing.duration * 0.2 && current < clip.timing.endTime
                    ? current : clip.timing.endTime)
                : clip.timing.startTime + min(max(clip.timing.leadInDuration, 0), clip.timing.duration)
            return Self.settledInteractionPreviewTime(
                playhead: current,
                startTime: clip.timing.startTime,
                settledStart: settledStart,
                endTime: clip.timing.endTime
            )
        // Overlays are manipulated on the frame the user is already viewing.
        case .mosaic, .sticker:
            return nil
        default:
            return nil
        }
    }

    private func makeEffectPrewarmPlans(
        for renderedFrame: CanvasRenderedFrame?
    ) -> [FrameRenderPlan] {
        guard !playbackController.isPlaying,
              editorStore.interaction == nil,
              !isCropping,
              let renderedFrame else { return [] }
        return effectPrewarmPlanCache.plans(
            around: renderedFrame.playbackTime,
            using: renderedFrame.layout.playbackEvaluation
        )
    }

}


/// The plate shown where the live canvas is paused or not yet drawn. When a
/// paused frame exists it stays as a soft, frosted memory of the picture so
/// the monitor never turns into an empty slab; a small note says why.
struct EditorCanvasRestingCover: View {
    var image: NSImage? = nil
    var showsNote = true

    var body: some View {
        ZStack {
            EditorTheme.stage
            if let image, let frosted = Self.frosted(image) {
                // A 40 px copy enlarged with smooth interpolation reads as
                // frosted glass without running a blur filter every frame.
                Color.clear
                    .overlay { Image(nsImage: frosted).resizable().interpolation(.high).scaledToFill() }
                    .overlay { EditorTheme.stage.opacity(0.5) }
                    .clipped()
            }
            if showsNote {
                HStack(spacing: 6) {
                    AppLineIcon(kind: .pause, size: 11)
                    Text("预览已暂停")
                        .font(.appUI(size: 12, weight: .medium))
                }
                .foregroundStyle(EditorTheme.secondaryText)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(EditorTheme.panelSurface, in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous).strokeBorder(EditorTheme.islandOutline, lineWidth: 1) }
            }
        }
    }

    @MainActor private static var frostedCache: (source: ObjectIdentifier, image: NSImage)?

    @MainActor private static func frosted(_ image: NSImage) -> NSImage? {
        let key = ObjectIdentifier(image)
        if let cached = frostedCache, cached.source == key { return cached.image }
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        let width = 40
        let height = max(Int((40 * image.size.height / image.size.width).rounded()), 1)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        let small = NSImage(size: NSSize(width: width, height: height))
        small.addRepresentation(rep)
        frostedCache = (key, small)
        return small
    }
}


/// Selection-frame handles: short white L-brackets hugging each corner and
/// small white bars at the edge midpoints, each with a thin accent rim so
/// they read on light and dark footage alike.
struct CropHandleGlyph: View {
    let handle: CropHandle
    let selection: CGSize
    @State private var hovered = false

    var body: some View {
        Canvas { context, size in
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            let arm = min(hovered ? 12 : 10, min(selection.width, selection.height) * 0.27)
            let horizontal = handle == .top || handle == .bottom
            let edge = horizontal ? selection.width : selection.height
            let bar = min(hovered ? 9 : 7, (edge - 2 * arm) * 0.24)
            if bar < 4, horizontal || handle == .left || handle == .right { return }
            var path = Path()
            switch handle {
            case .topLeft:
                path.move(to: CGPoint(x: c.x, y: c.y + arm)); path.addLine(to: c); path.addLine(to: CGPoint(x: c.x + arm, y: c.y))
            case .topRight:
                path.move(to: CGPoint(x: c.x - arm, y: c.y)); path.addLine(to: c); path.addLine(to: CGPoint(x: c.x, y: c.y + arm))
            case .bottomRight:
                path.move(to: CGPoint(x: c.x, y: c.y - arm)); path.addLine(to: c); path.addLine(to: CGPoint(x: c.x - arm, y: c.y))
            case .bottomLeft:
                path.move(to: CGPoint(x: c.x + arm, y: c.y)); path.addLine(to: c); path.addLine(to: CGPoint(x: c.x, y: c.y - arm))
            case .top, .bottom:
                path.move(to: CGPoint(x: c.x - bar, y: c.y)); path.addLine(to: CGPoint(x: c.x + bar, y: c.y))
            case .left, .right:
                path.move(to: CGPoint(x: c.x, y: c.y - bar)); path.addLine(to: CGPoint(x: c.x, y: c.y + bar))
            }
            context.stroke(path, with: .color(.white),
                           style: StrokeStyle(lineWidth: 2.5, lineCap: .square, lineJoin: .miter))
        }
        .frame(width: 30, height: 30)
        .onHover { hovered = $0 }
        .animation(SpringMotion.micro, value: hovered)
    }
}
