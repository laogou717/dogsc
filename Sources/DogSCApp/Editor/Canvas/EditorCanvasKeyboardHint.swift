import CoreImage
import RecorderCore
import SwiftUI

/// The compositor has already measured the localized label, animated its
/// entrance and moved it clear of captions. Pick that same capsule in points.
struct CanvasKeyboardHintTarget {
    let rect: CGRect
    let id: KeyboardHintClip.ID
    let title: String

    init?(scene: FrameScene, canvasSize: CGSize, evaluation: CanvasPlaybackEvaluationContext) {
        guard let hint = scene.keyboardHint, let pointer = evaluation.pointerTrack,
              let rect = Self.rect(in: scene, canvasSize: canvasSize) else { return nil }
        // One uninterrupted animation can span several separately editable
        // pieces. At a cut the piece on the right owns the first frame.
        let clips = pointer.keyboardClips(edits: evaluation.project.timeline.keyboardEdits)
        var low = 0, high = clips.count
        while low < high {
            let mid = (low + high) / 2
            if clips[mid].endTime <= scene.time { low = mid + 1 } else { high = mid }
        }
        guard low < clips.count, clips[low].startTime <= scene.time,
              clips[low].activity == hint.activity, !clips[low].edit.suppressesPicture else { return nil }
        self.rect = rect
        id = clips[low].id
        title = hint.activity.shortcut ?? appLocalized("正在输入")
    }

    static func rect(in scene: FrameScene, canvasSize: CGSize) -> CGRect? {
        guard let hint = scene.keyboardHint, canvasSize.width > 0, canvasSize.height > 0 else { return nil }
        let raster = CGRect(x: 0, y: 0, width: scene.canvasSize.width, height: scene.canvasSize.height)
        let subtitle = scene.layerOrder.contains(.subtitles) ? scene.subtitle : nil
        guard let extent = KeyboardHintRasterizer.image(for: hint, canvas: raster, subtitle: subtitle)?.extent
        else { return nil }
        let sx = canvasSize.width / raster.width, sy = canvasSize.height / raster.height
        return CGRect(x: extent.minX * sx, y: (raster.height - extent.maxY) * sy,
                      width: extent.width * sx, height: extent.height * sy)
    }
}

/// Match the circular end caps of the rendered plate, including its corners.
private struct KeyboardHintPlate: Shape {
    func path(in rect: CGRect) -> Path {
        let radius = min(rect.width, rect.height) / 2
        return Path(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
    }
}

struct CanvasKeyboardHintOverlay: View {
    let target: CanvasKeyboardHintTarget
    let chrome: CanvasObjectInteractionChrome
    let select: () -> Void
    let hover: (Bool) -> Void

    var body: some View {
        KeyboardHintPlate()
            .fill(.clear)
            .contentShape(KeyboardHintPlate())
            .overlay {
                KeyboardHintPlate().stroke(chrome.strokeColor, style: StrokeStyle(lineWidth: chrome.lineWidth, lineJoin: .round))
                    .padding(-2)
                    .allowsHitTesting(false)
            }
            .frame(width: target.rect.width, height: target.rect.height)
            .onTapGesture(perform: select)
            .onHover(perform: hover)
            .accessibilityLabel(Text(verbatim: target.title))
            .accessibilityIdentifier("editor.monitor.keyboardHint")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { select() }
            .position(x: target.rect.midX, y: target.rect.midY)
    }
}

extension CanvasPreview {
    /// During playback the native monitor advances independently of SwiftUI.
    /// Resolve only on a tap, without installing a full-canvas gesture layer.
    func selectPlayingKeyboardHint(at point: CGPoint, layout: CanvasPreviewLayout, canvasSize: CGSize) -> Bool {
        guard playbackController.isPlaying, showsEditingControls, isEditorActive, !isCropping,
              !isSplitterResizing, layout.playbackEvaluation.project.timeline.showsKeyboardHints == true else { return false }
        let evaluation = layout.playbackEvaluation
        let scene = evaluation.playbackFrame(at: playbackController.latestOutputTime).semanticScene
        guard let target = CanvasKeyboardHintTarget(scene: scene, canvasSize: canvasSize, evaluation: evaluation),
              KeyboardHintPlate().path(in: target.rect).contains(point) else { return false }
        playbackController.pause()
        selectKeyboardHint(target)
        return true
    }

    func selectKeyboardHint(_ target: CanvasKeyboardHintTarget) {
        if editorStore.cameraSyncSelection != nil { playbackController.cancelCameraSyncAudition() }
        playbackController.endHoverPreview()
        editorStore.clearWorkspaceSelection()
        onCanvasFocused()
        editorStore.showsKeyboardTrack = true
        editorStore.selection = .keyboard(target.id)
        editorStore.keyboardInspectorRevealID = UUID()
        onKeyboardSelected()
    }
}
