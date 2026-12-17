import AppKit
import CoreImage
import RecorderCore
import SwiftUI

/// Read the selected occurrence once, then use the same decoded frames for
/// all six looks. No extra player, seek, or temporary writes to the project.
struct EditorSceneGallery: View {
    let session: EditorMediaSession
    let reference: Reference
    let onChoose: (EditorStylePreset) -> Void
    @State private var pictures: [EditorSceneLook: CGImage] = [:]

    struct Reference {
        let segment: ResolvedRecordingSegment?
        let appearance: RecorderProject
        let time: TimeInterval
        let cameraOnly: Bool
        let insertedURL: URL?

        init(project: RecorderProject, segment: ResolvedRecordingSegment?, playhead: TimeInterval,
             insertedURL: URL?) {
            self.segment = segment
            appearance = project.sceneProject(forSegmentID: segment?.id)
            if let segment {
                let middle = (segment.outputStart + segment.outputEnd) / 2
                time = segment.outputStart <= playhead && playhead < segment.outputEnd ? playhead : middle
                let capture = project.source(segment.sourceID)?.capture ?? project.capture
                cameraOnly = segment.media == nil && capture.source == .cameraOnly
            } else {
                time = playhead
                cameraOnly = project.capture.source == .cameraOnly
            }
            self.insertedURL = insertedURL
        }

        @MainActor
        func frames(session: EditorMediaSession) async -> (CGImage, CGImage?)? {
            let size = CGSize(width: 384, height: 288)
            if let segment, let media = segment.media, media.motionPath != nil || media.imagePath != nil {
                guard let insertedURL else { return nil }
                let local = segment.sourceStart + (time - segment.outputStart) * segment.playbackRate
                let thumb = await InsertedMediaFrameCache.shared.thumbnail(media: media, path: insertedURL.path, time: local)
                guard let frame = thumb?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
                return (frame, nil)
            }
            let camera = await session.cameraThumbnail(atOutputTime: time, maximumSize: cameraOnly ? size : CGSize(width: 112, height: 96))
            if cameraOnly, let camera { return (camera, camera) }
            guard !Task.isCancelled, let image = await session.thumbnail(atOutputTime: time, maximumSize: size) else { return nil }
            return (image, camera)
        }

        /// The gallery illustrates framing and grading, independent of the
        /// timeline's current zoom animation, title, and subtitle tracks.
        func render(_ look: EditorSceneLook, screen: CGImage, camera: CGImage?) async -> CGImage? {
            let current = look.applying(to: appearance, cameraOnly: cameraOnly)
            var preview = RecorderProject(canvas: current.canvas)
            preview.openingSequence.isEnabled = false
            preview.camera = current.camera
            if cameraOnly { preview.capture.source = .cameraOnly }
            let ratio = current.canvas.resolvedFixedAspectRatio ?? 16 / 9
            let width = min(288, 164 * ratio).rounded()
            let height = (width / ratio).rounded()
            let scene = FrameSceneEvaluator.scene(
                project: preview, time: 0, canvasSize: .init(width: width, height: height),
                sourceAspectRatio: Double(screen.width) / Double(max(screen.height, 1)),
                cameraSourceSize: camera.map { .init(width: Double($0.width), height: Double($0.height)) },
                layoutAspectRatio: ratio
            )
            let resources = SharedFrameRenderResources(screen: CIImage(cgImage: screen),
                                                       camera: camera.map { CIImage(cgImage: $0) })
            return await EditorFramePreviewRasterizer.shared.image(scene: scene, resources: resources, drawBackground: true)
        }
    }

    var body: some View {
        Grid(horizontalSpacing: 4, verticalSpacing: 5) {
            GridRow { tile(.native); tile(.presentation); tile(.vertical) }
            GridRow { tile(.square); tile(.cinema); tile(.walkthrough) }
        }
        .task(id: session.prepared?.generation) {
            guard let (screen, camera) = await reference.frames(session: session) else { return }
            var rendered: [EditorSceneLook: CGImage] = [:]
            for look in EditorSceneLook.allCases {
                guard !Task.isCancelled else { return }
                rendered[look] = await reference.render(look, screen: screen, camera: camera)
            }
            if !Task.isCancelled { withAnimation(SpringMotion.fade) { pictures = rendered } }
        }
    }

    private func tile(_ look: EditorSceneLook) -> some View {
        let current = reference.segment?.sceneStyle?.presetID == look.id
        return Button {
            onChoose(look.preset(for: reference.appearance, cameraOnly: reference.cameraOnly))
        } label: {
            VStack(spacing: 7) {
                ZStack {
                    if let image = pictures[look] {
                        Image(decorative: image, scale: 2).resizable().interpolation(.high).scaledToFit()
                    } else {
                        let aspect = CanvasStyle(aspectRatio: look.ratio).resolvedFixedAspectRatio ?? 16/9
                        RoundedRectangle(cornerRadius: 3).strokeBorder(EditorTheme.chrome(0.22), lineWidth: 1.5)
                            .aspectRatio(aspect, contentMode: .fit)
                            .frame(width: 54, height: 39)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 78)
                .background(EditorTheme.controlWell)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                HStack(spacing: 4) {
                    Text(look.title).font(.appUI(size: 12, weight: .semibold))
                        .foregroundStyle(current ? EditorTheme.accent : EditorTheme.primaryText)
                    Spacer(minLength: 0)
                    Text(look.ratio.rawValue).font(.appUI(size: 10)).monospacedDigit()
                        .foregroundStyle(EditorTheme.secondaryText)
                }.padding(.horizontal, 2)
            }
            .frame(width: 138).padding(6)
            .background(current ? EditorTheme.accent.opacity(0.10) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 10))
        .accessibilityAddTraits(current ? .isSelected : [])
        .accessibilityIdentifier("scene-look-\(look.rawValue)")
    }
}
