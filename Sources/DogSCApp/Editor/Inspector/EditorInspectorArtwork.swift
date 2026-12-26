import AppKit
import CoreImage
import RecorderCore
import SwiftUI

// Inspector pages open with a picture of what they control, painted from the
// project's own paused frame on the user's desktop, like the settings pages.
// Artwork is decorative: it never takes hits or enters the accessibility tree.

/// Keep footage and effect examples on the same neutral well as the controls.
private enum InspectorRaster {
    static let context = CIContext(options: [.cacheIntermediates: false])
}

struct EditorInspectorStage<Content: View>: View {
    var height: CGFloat = 148
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: EditorInterfaceRadius.card, style: .continuous)
        ZStack {
            EditorTheme.inset
            content()
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .clipShape(shape)
        .overlay { shape.strokeBorder(EditorTheme.hairline, lineWidth: 1) }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
/// The paused screen frame as a floating window, or a calm sheet before a
/// frame is available.
struct EditorStageScreen: View {
    let image: NSImage?
    var radius: CGFloat = 6

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            Color(white: 0.96)
            if let image {
                Color.clear.overlay {
                    Image(nsImage: image).resizable().scaledToFill()
                }
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach([0.7, 0.9, 0.5], id: \.self) { width in
                        GeometryReader { proxy in
                            Capsule().fill(Color.black.opacity(0.1))
                                .frame(width: proxy.size.width * width, height: 4)
                        }
                        .frame(height: 4)
                    }
                }
                .padding(12)
            }
        }
        .clipShape(shape)
        .shadow(color: .black.opacity(0.28), radius: 8, y: 4)
    }
}

/// The screen keeps the video's own proportions and fits inside a box of
/// the stage's fractions on both axes, so any frame — wide or tall — shows
/// as a floating window on the desktop instead of a cropped slice.
func editorStageScreenSize(in stage: CGSize, image: NSImage?, widthFraction: CGFloat, heightLimit: CGFloat = 0.8) -> CGSize {
    let box = CGSize(width: stage.width * widthFraction, height: stage.height * heightLimit)
    guard let size = image?.size, size.width > 1, size.height > 1 else {
        let width = min(box.width, box.height * 16.0 / 9.0)
        return CGSize(width: width, height: width * 9.0 / 16.0)
    }
    let scale = min(box.width / size.width, box.height / size.height)
    return CGSize(width: size.width * scale, height: size.height * scale)
}

// MARK: - Opening

/// A short example from the opening recording. Browsing another clip must
/// never replace it. Each adjustment plays once, then the stage goes idle.
struct EditorOpeningStage: View {
    let sequence: OpeningSequence
    let mediaSession: EditorMediaSession
    let elements: [OpeningSequenceElement]
    var isPaused = false
    var height: CGFloat = 146
    @Environment(\.editorIsActive) private var isEditorActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Source: Equatable {
        let generation: UInt64?
        let cameraRevision: UInt64
        let hasCamera: Bool
    }
    private struct Artwork {
        let source: Source
        let frame: CGImage?
        let screen: NSImage?
        let camera: NSImage?
    }
    @State private var artwork: Artwork?
    @State private var startDate: Date?

    private var source: Source {
        Source(generation: mediaSession.prepared?.generation, cameraRevision: mediaSession.cameraTimingRevision,
               hasCamera: elements.contains(.camera))
    }
    private var preview: OpeningSequence? {
        guard sequence.isEnabled, !isPaused, isEditorActive, !reduceMotion, artwork?.source == source else { return nil }
        return sequence
    }
    private var playScale: Double { min(1, 2.4 / max(sequence.duration, 0.01)) }

    var body: some View {
        EditorInspectorStage(height: height) {
            TimelineView(.animation(minimumInterval: 1.0 / 60, paused: startDate == nil)) { timeline in
                let elapsed = startDate.map { timeline.date.timeIntervalSince($0) } ?? .infinity
                if sequence.isEnabled, sequence.preset.isEditorial, let source = artwork?.frame {
                    // Keep a representative still after the one-shot preview.
                    let time = startDate == nil ? sequence.duration * 0.18 : elapsed / playScale
                    editorialFrame(source, time: time)
                } else {
                    scene(time: elapsed / playScale)
                }
            }
        }
        .saturation(sequence.isEnabled ? 1 : 0.35)
        .overlay(alignment: .bottomLeading) {
            if !sequence.isEnabled {
                Text(appLocalized("未启用"))
                    .font(.appUI(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .frame(height: 20)
                    .background(.black.opacity(0.5), in: Capsule())
                    .padding(10)
                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .bottomLeading)))
                    .accessibilityHidden(true)
            }
        }
        .animation(SpringMotion.hover, value: sequence.isEnabled)
        .task(id: source) { [source] in
            guard let plan = mediaSession.mediaPlan, let first = plan.primary.slices.first else {
                artwork = nil
                return
            }
            func image(_ frame: CGImage?) -> NSImage? {
                frame.map { NSImage(cgImage: $0, size: .zero) }
            }
            let screen = await mediaSession.thumbnail(atOutputTime: first.outputStart,
                maximumSize: CGSize(width: 448, height: 244))
            guard !Task.isCancelled else { return }
            var camera: CGImage?
            if source.hasCamera, let slice = plan.camera?.slices.first,
               slice.sourceID == first.sourceID, slice.outputStart < first.outputEnd {
                let time = slice.outputStart + min(0.05, (min(slice.outputEnd, first.outputEnd) - slice.outputStart) / 2)
                camera = await mediaSession.cameraThumbnail(atOutputTime: time,
                    maximumSize: CGSize(width: 128, height: 110))
            }
            guard !Task.isCancelled else { return }
            artwork = Artwork(source: source, frame: screen, screen: image(screen), camera: image(camera))
        }
        .task(id: preview) { [preview] in
            startDate = nil
            guard let preview else { return }
            do {
                try await Task.sleep(for: .milliseconds(130))
                startDate = Date()
                try await Task.sleep(for: .seconds(preview.duration * playScale))
                startDate = nil
            } catch { return }
        }
    }


    private func editorialFrame(_ frame: CGImage, time: Double) -> some View {
        let source = CIImage(cgImage: frame)
        let focus = mediaSession.mediaPlan?.pointer.openingFocus() ?? .init(x: 0.5, y: 0.5)
        let opening = FrameOpening(sequence: sequence, time: time, focus: focus)
        let result = opening.map { SharedFrameRenderer.renderOpening(source, $0, extent: source.extent) } ?? source
        let preview = InspectorRaster.context.createCGImage(result, from: source.extent) ?? frame
        return Image(decorative: preview, scale: 1).resizable().scaledToFit()
    }

    private func scene(time: Double) -> some View {
        let screenImage = artwork?.screen
        let included = elements.filter { sequence.includedElements.contains($0) }
        let stagger = min(sequence.stagger, sequence.maximumStagger(for: included.count))
        let elementDuration = max(
            sequence.duration - stagger * Double(max(included.count - 1, 0)),
            OpeningSequence.minimumElementDuration
        )
        func progress(_ element: OpeningSequenceElement) -> Double {
            guard sequence.isEnabled, let slot = included.firstIndex(of: element) else { return 1 }
            let start = Double(slot) * stagger
            return sequence.preset.progress((time - start) / elementDuration, curve: sequence.motionCurve)
        }
        return GeometryReader { proxy in
            let size = proxy.size
            let screenSize = editorStageScreenSize(in: size, image: screenImage, widthFraction: 0.66, heightLimit: 0.64)
            ZStack {
                EditorStageScreen(image: screenImage)
                    .frame(width: screenSize.width, height: screenSize.height)
                    .modifier(OpeningEntrance(progress: progress(.screen), preset: sequence.preset, side: -1, isScreen: true))
                    .position(x: size.width / 2, y: size.height * 0.54)

                if elements.contains(.stickers) {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(EditorTheme.accent)
                        .overlay { AppLineIcon(kind: .sparkle, size: 14).foregroundStyle(EditorTheme.onAccentFill) }
                        .frame(width: 38, height: 30)
                        .rotationEffect(.degrees(-6))
                        .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
                        .modifier(OpeningEntrance(progress: progress(.stickers), preset: sequence.preset, side: -1))
                        .position(x: size.width * 0.2 + 4, y: size.height * 0.24)
                }

                if elements.contains(.camera) {
                    Circle()
                        .fill(EditorTheme.segmentThumb)
                        .overlay {
                            if let camera = artwork?.camera {
                                Image(nsImage: camera).resizable().scaledToFill().clipShape(Circle())
                            } else {
                                AppLineIcon(kind: .person, size: 18).foregroundStyle(EditorTheme.secondaryText)
                            }
                        }
                        .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
                        .frame(width: 42, height: 42)
                        .shadow(color: .black.opacity(0.3), radius: 5, y: 2)
                        .modifier(OpeningEntrance(progress: progress(.camera), preset: sequence.preset, side: 1))
                        .position(x: size.width * 0.8, y: size.height * 0.72)
                }
            }
        }
    }
}

/// Mirrors the renderer's curve language for the preview only.
enum ElementMotionPreview {
    static func progress(_ linear: Double, curve: ElementMotionCurve) -> Double {
        let x = min(max(linear.isFinite ? linear : 1, 0), 1)
        switch curve {
        case .smooth: return x * x * x * (x * (x * 6 - 15) + 10)
        case .swift: return 1 - pow(1 - x, 4)
        case .gentle: return 1 - pow(1 - x, 3)
        }
    }
}

private struct OpeningEntrance: ViewModifier {
    let progress: Double
    let preset: OpeningSequencePreset
    let side: CGFloat
    var isScreen = false

    func body(content: Content) -> some View {
        let remaining = 1 - progress
        let turn = remaining * (1 + 1.7 * progress)
        switch preset {
        case .spotlight, .triptych, .headline:
            content
        case .rise3D, .orbit3D, .focusIn:
            if !isScreen {
                content.scaleEffect(1 - 0.12 * remaining)
                    .offset(y: 12 * remaining).opacity(min(1, progress * 1.6))
            } else if preset == .focusIn {
                content.scaleEffect(1 + 0.14 * remaining).blur(radius: 4 * remaining * remaining)
            } else {
                let up = preset == .rise3D
                content
                    .rotation3DEffect(.degrees((up ? 21 : -29) * turn),
                                      axis: (x: up ? 1 : 0.24, y: up ? -0.28 : 1, z: 0), perspective: 0.75)
                    .scaleEffect(1 - 0.19 * turn)
                    .offset(x: up ? 0 : -260 * remaining, y: up ? 155 * remaining : 0)
                    .opacity(min(1, progress * 5))
            }
        case .converge:
            content
                .scaleEffect(0.78 + 0.22 * progress)
                .opacity(progress)
        case .sideSlide:
            content
                .offset(x: side * 70 * remaining)
                .opacity(progress)
        case .light3D:
            content
                .rotation3DEffect(.degrees(32 * remaining), axis: (x: 1, y: side * 0.4, z: 0), perspective: 0.6)
                .scaleEffect(0.9 + 0.1 * progress)
                .opacity(progress)
        }
    }
}

// MARK: - Zoom

/// The zoom track explained by doing it: a focus point glides across the
/// frame, the viewfinder arms close around it, and the picture settles into
/// a closer view — then drifts on to the next subject. The same grammar the
/// export renderer speaks.
struct EditorZoomStage: View {
    let screenImage: NSImage?
    var height: CGFloat = 136
    @Environment(\.editorIsActive) private var isEditorActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var startDate = Date()

    @State private var hovered = false

    /// Illustrations play while the pointer rests on them, never on their own.
    private var animates: Bool { isEditorActive && !reduceMotion && hovered }
    private static let cycle: Double = 3.6
    /// Focus points in the screen window's own unit space.
    private static let focusA = UnitPoint(x: 0.63, y: 0.38)
    private static let focusB = UnitPoint(x: 0.36, y: 0.62)

    /// Smoothstep between two times.
    private func ramp(_ t: Double, _ a: Double, _ b: Double) -> Double {
        let x = min(max((t - a) / (b - a), 0), 1)
        return x * x * (3 - 2 * x)
    }

    var body: some View {
        EditorInspectorStage(height: height) {
            GeometryReader { proxy in
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animates)) { timeline in
                    let elapsed = animates ? timeline.date.timeIntervalSince(startDate) : 0
                    let cycleIndex = Int(floor(elapsed / Self.cycle))
                    let t = elapsed.truncatingRemainder(dividingBy: Self.cycle) / Self.cycle
                    scene(t: t, cycle: cycleIndex, in: proxy.size)
                }
            }
        }
        .contentShape(Rectangle())
        .onHover { inside in
            hovered = inside
            if inside { startDate = Date() }
        }
    }

    @ViewBuilder
    private func scene(t: Double, cycle: Int, in stage: CGSize) -> some View {
        // Each cycle zooms one focus in, releases, travels, then zooms the next.
        let from = cycle.isMultiple(of: 2) ? Self.focusA : Self.focusB
        let to = cycle.isMultiple(of: 2) ? Self.focusB : Self.focusA
        let zoom = min(max(1 - ramp(t, 0.14, 0.34) + ramp(t, 0.58, 0.84), 0), 1)
        let travel = ramp(t, 0.32, 0.62)
        let focus = UnitPoint(
            x: from.x + (to.x - from.x) * travel,
            y: from.y + (to.y - from.y) * travel
        )
        let screen = editorStageScreenSize(in: stage, image: screenImage, widthFraction: 0.6, heightLimit: 0.7)
        let focusPoint = CGPoint(
            x: (stage.width - screen.width) / 2 + focus.x * screen.width,
            y: (stage.height - screen.height) / 2 + focus.y * screen.height
        )
        ZStack {
            EditorStageScreen(image: screenImage)
                .frame(width: screen.width, height: screen.height)
                .overlay {
                    CaptureViewfinder(inset: 16 - 10 * zoom, arm: 10 + 6 * zoom, radius: 6)
                        .stroke(.white, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .shadow(color: .black.opacity(0.35), radius: 2)
                }
                .scaleEffect(1 + 0.2 * zoom, anchor: focus)
                .position(x: stage.width / 2, y: stage.height / 2)

            // The focus dot: visible while the camera travels, resting inside
            // the arms once the zoom has settled.
            Circle()
                .fill(.white)
                .frame(width: 9, height: 9)
                .overlay { Circle().strokeBorder(.white.opacity(0.5), lineWidth: 3) }
                .shadow(color: .black.opacity(0.35), radius: 2)
                .opacity(min(travel, 1 - zoom) > 0 ? 1 : 0.55)
                .position(focusPoint)
        }
    }
}

// MARK: - Screen 3D

/// Render the actual 3D transition on the paused picture. Only the small
/// illustration is animated, and only for one pass while hovered.
struct EditorScreenMotionStage: View {
    let screenImage: NSImage?
    let canvas: CanvasStyle
    let motion: MotionStyle
    let style: ScreenMotionCreationStyle?
    @Environment(\.editorIsActive) private var isEditorActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var startDate: Date?
    @State private var hovered = false

    private var shot: ScreenMotionClip {
        let lead = style?.leadInDuration ?? motion.defaultZoomTransitionDuration
        let timing = TransitionTiming(startTime: 0, duration: lead + 0.62, leadInDuration: lead,
            easing: style?.easing ?? motion.defaultZoomEasing,
            returnDuration: style?.returnDuration ?? motion.defaultZoomTransitionDuration)
        return MotionInspectorLogic.screenClip(timing: timing, style: style, canvas: canvas)
    }

    var body: some View {
        let clip = shot
        let duration = clip.timing.effectEndTime
        let animates = hovered && isEditorActive && !reduceMotion
        return EditorInspectorStage(height: 170) {
            if let image = screenImage?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                let source = CIImage(cgImage: image)
                let project = example(clip)
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: startDate == nil)) { tick in
                    let restingTime = reduceMotion ? clip.timing.duration - 0.1 : duration
                    let time = startDate.map { max(0, tick.date.timeIntervalSince($0)) } ?? restingTime
                    frame(source, project: project, time: time)
                }
            } else {
                let target = clip.target
                EditorStageScreen(image: nil).frame(width: 165, height: 94)
                    .rotation3DEffect(.degrees(target.rotationX), axis: (x: 1, y: 0, z: 0))
                    .rotation3DEffect(.degrees(target.rotationY), axis: (x: 0, y: 1, z: 0))
                    .rotationEffect(.degrees(target.rotationZ))
            }
        }
        .background(Color.clear.contentShape(Rectangle()))
        .onHover { hovered = $0 }
        .task(id: animates) {
            startDate = animates ? Date() : nil
            guard animates else { return }
            do {
                try await Task.sleep(for: .seconds(duration))
                startDate = nil
            } catch { return }
        }
    }

    private func example(_ clip: ScreenMotionClip) -> RecorderProject {
        var project = RecorderProject(canvas: CanvasStyle(padding: 175, contentScale: canvas.contentScale,
            contentPosition: canvas.contentPosition, cornerRadius: 38), motion: motion)
        project.timeline.screenMotionClips = [clip]
        return project
    }

    private func frame(_ source: CIImage, project: RecorderProject, time: Double) -> some View {
        let scene = FrameSceneEvaluator.scene(project: project, time: time,
            canvasSize: .init(width: 600, height: 340), sourceAspectRatio: source.extent.width / source.extent.height)
        let image = SharedFrameRenderer.render(scene: scene, resources: .init(screen: source),
            over: CIImage(color: .clear).cropped(to: CGRect(x: 0, y: 0, width: 600, height: 340)))
        return Group {
            if let output = InspectorRaster.context.createCGImage(image, from: image.extent) {
                Image(decorative: output, scale: 2).resizable().scaledToFit()
            }
        }
    }
}

// MARK: - Segment map

/// One thin film strip: every primary segment in output order, the edited
/// one raised and lit. Reading "which clip is this" takes a glance instead
/// of a number.
struct EditorSegmentMap: View {
    let segments: [ResolvedRecordingSegment]
    let selectedIndex: Int
    let totalDuration: TimeInterval

    /// A 280-point strip can show a few dozen separate cuts. Join adjacent
    /// hairline spans, then paint the current segment last, even at an edge.
    struct Marks {
        var spans = [CGRect]()
        var focus: CGRect?
    }

    func marks(in size: CGSize) -> Marks {
        var result = Marks()
        guard size.width > 0, totalDuration > 0 else { return result }
        let scale = size.width / totalDuration
        var runStart: CGFloat?
        func finishRun(at end: CGFloat) {
            if let start = runStart, end > start {
                result.spans.append(CGRect(x: start, y: size.height / 2 - 3.5, width: end - start, height: 7))
            }
            runStart = nil
        }
        for (index, segment) in segments.enumerated() {
            let left = segment.outputStart * scale
            let width = segment.outputDuration * scale
            if index == selectedIndex {
                let length = min(size.width, max(width - 2, 4))
                let x = min(size.width - length, max(0, left + (width - length) / 2))
                result.focus = CGRect(x: x, y: size.height / 2 - 6, width: length, height: 12)
            }
            if width < 5 {
                if runStart == nil { runStart = left }
            } else {
                finishRun(at: left)
                if index != selectedIndex {
                    result.spans.append(CGRect(x: left + 1, y: size.height / 2 - 3.5, width: width - 2, height: 7))
                }
            }
        }
        finishRun(at: size.width)
        return result
    }

    var body: some View {
        let track = EditorTheme.chrome(0.06)
        let normal = EditorTheme.chrome(0.17)
        let selected = EditorTheme.accent
        Canvas { context, size in
            let marks = marks(in: size)
            context.fill(Capsule().path(in: CGRect(origin: .zero, size: size)), with: .color(track))
            var path = Path()
            for frame in marks.spans {
                path.addPath(Capsule().path(in: frame))
            }
            context.fill(path, with: .color(normal))
            if let frame = marks.focus {
                context.addFilter(.shadow(color: selected.opacity(0.35), radius: 3))
                context.fill(Capsule().path(in: frame), with: .color(selected))
            }
        }
        .frame(height: 14)
        .accessibilityHidden(true)
    }
}

/// Small, fixed posters keep the chooser calm while the stage above it moves.
struct EditorOpeningChoice: View {
    let preset: OpeningSequencePreset
    let selected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            VStack(spacing: 5) {
                ZStack {
                    LinearGradient(colors: [Color(red: 0.04, green: 0.1, blue: 0.26),
                                            Color(red: 0.12, green: 0.44, blue: 0.96)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    if preset == .headline {
                        Text("Aa").font(.appUI(size: 24, weight: .bold)).foregroundStyle(.white)
                            .overlay(alignment: .bottom) { Capsule().fill(.cyan).frame(height: 2).offset(y: 2) }
                    } else if preset == .triptych {
                        HStack(spacing: 2) {
                            ForEach(0..<3) { index in
                                LinearGradient(colors: [.white.opacity(0.85), .cyan.opacity(0.26), .clear],
                                    startPoint: .topLeading, endPoint: .bottomTrailing)
                                    .offset(y: [9.0, 0.0, -8.0][index])
                            }
                        }
                        .rotationEffect(.degrees(-12)).scaleEffect(1.22)
                    } else {
                        Circle().fill(.cyan).frame(width: 32, height: 32).blur(radius: 10)
                        Circle().strokeBorder(.white.opacity(0.7), lineWidth: 1).frame(width: 33, height: 33)
                        Image(systemName: "cursorarrow").font(.system(size: 16)).foregroundStyle(.white)
                    }
                }
                .frame(height: 46).clipShape(RoundedRectangle(cornerRadius: 7))
                Text(appLocalized(preset.rawValue)).font(EditorTypography.helper)
                    .foregroundStyle(selected ? EditorTheme.focus : EditorTheme.primaryText)
            }
            .padding(4)
            .background(selected ? EditorTheme.focus.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? EditorTheme.focus : .clear, lineWidth: 1.5) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(appLocalized(preset.rawValue))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
