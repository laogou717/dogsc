import RecorderCore
import SwiftUI

/// Selection chrome only. It lives outside the composition, so a guide to
/// the completed path at the first frame cannot leak into playback/export.
struct InkCanvasHandles: View {
    typealias Handle = InkCanvasGeometry.Handle

    let store: EditorStore
    let id: UUID
    let geometry: InkCanvasGeometry
    let progress: Double
    let onFocus: () -> Void
    let onError: (String) -> Void

    private struct Drag {
        let id: UUID
        let handle: Handle
        let original: StickerClip
        let geometry: InkCanvasGeometry
    }
    @State private var active: Drag?
    @GestureState private var held = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            guide.allowsHitTesting(false).accessibilityHidden(true)
            ForEach(geometry.handles, id: \.self) { handle in
                handleView(handle)
                    .highPriorityGesture(gesture(handle))
                    .help(appLocalized(handle.title))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(appLocalized(handle.title))
                    .accessibilityIdentifier("editor.ink.\(handle)")
                    .position(geometry.point(handle))
                    .zIndex(active?.handle == handle ? 2 : 1)
            }
        }
        .frame(width: geometry.canvas.width, height: geometry.canvas.height, alignment: .topLeading)
        .transaction { $0.animation = nil }
        .onDisappear { cancel() }
        .onChange(of: held) { _, value in if !value { cancel() } }
        .onChange(of: store.interaction?.id) { _, value in
            if let active, active.id != value { self.active = nil }
        }
    }

    @ViewBuilder private var guide: some View {
        let g = geometry.ink
        if progress < 1, let raster = InkRenderer.raster(g, progress: 1, pixelsPerPoint: max(1, geometry.scale * 2)) {
            let size = raster.size
            Image(decorative: raster.image, scale: 1).resizable()
                .frame(width: size.width * geometry.scale, height: size.height * geometry.scale)
                .rotationEffect(.radians(geometry.angle))
                .opacity(progress == 0 ? 0.64 : 0.26 * (1 - progress))
                .position(geometry.center)
        }
        if g.kind == .pointer {
            let a = geometry.point(.approach), b = geometry.point(.target)
            Path { p in p.move(to: a); p.addLine(to: b) }
                .stroke(EditorTheme.selectionTint, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
        }
    }

    @ViewBuilder private func handleView(_ handle: Handle) -> some View {
        let editing = active?.handle == handle
        let accent = EditorTheme.selectionTint
        switch handle {
        case let .edge(x, y):
            if x != 0 && y != 0 {
                EditorCanvasHandle(active: editing, size: 9)
                    .rotationEffect(.radians(geometry.angle))
            } else {
                Capsule()
                    .fill(editing ? accent : Color.white)
                    .overlay(Capsule().strokeBorder(editing ? Color.white : accent, lineWidth: 1.5))
                    .frame(width: x == 0 ? 17 : 7, height: x == 0 ? 7 : 17)
                    .shadow(color: .black.opacity(0.18), radius: 1.5, y: 0.5)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
                    .rotationEffect(.radians(geometry.angle))
                    .editorCursor(.crosshair)
            }
        case .bend:
            RoundedRectangle(cornerRadius: 2).fill(editing ? accent : Color.white)
                .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(editing ? Color.white : accent, lineWidth: 1.5))
                .frame(width: 10, height: 10)
                .rotationEffect(.degrees(45))
                .shadow(color: .black.opacity(0.18), radius: 1.5, y: 0.5)
                .frame(width: 24, height: 24).contentShape(Circle()).editorCursor(.crosshair)
        default:
            Circle().fill(.white)
                .overlay(Circle().strokeBorder(accent, lineWidth: 1.5))
                .overlay {
                    if handle == .end || handle == .target || editing {
                        Circle().fill(accent).padding(3.5)
                    }
                }
                .frame(width: editing ? 15 : 13, height: editing ? 15 : 13)
                .shadow(color: .black.opacity(0.22), radius: 1.75, y: 0.5)
                .frame(width: 26, height: 26).contentShape(Circle()).editorCursor(.crosshair)
        }
    }

    private func gesture(_ handle: Handle) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named(CanvasPreview.stickerTargetCoordinateSpace))
            .updating($held) { _, held, _ in held = true }
            .onChanged { value in
                if active == nil {
                    onFocus()
                    guard store.selection == .sticker(id),
                          let clip = store.project.timeline.stickerClips.first(where: { $0.id == id }) else { return }
                    store.beginInteraction(tool: .select, selection: .sticker(id))
                    guard let token = store.interaction?.id else { return }
                    active = Drag(id: token, handle: handle, original: clip, geometry: geometry)
                }
                guard let drag = active, drag.handle == handle else { return }
                EditorDragFrameCoalescer.shared.submit { update(drag, delta: value.translation) }
            }
            .onEnded { value in
                guard let drag = active, drag.handle == handle, store.interaction?.id == drag.id else { return }
                EditorDragFrameCoalescer.shared.flush()
                update(drag, delta: value.translation)
                active = nil
                do { _ = try store.commitInteraction(actionName: "调整标注") }
                catch { store.cancelInteraction(); onError(appErrorDescription(error)) }
            }
    }

    private func update(_ drag: Drag, delta: CGSize) {
        guard store.interaction?.id == drag.id else { return }
        let clip = drag.geometry.dragging(drag.handle, by: delta, from: drag.original)
        store.updateTimelineInteraction(updatesTimeline: false) { project in
            guard let i = project.timeline.stickerClips.firstIndex(where: { $0.id == id }) else { return }
            project.timeline.stickerClips[i] = clip
        }
    }

    private func cancel() {
        if let active, store.interaction?.id == active.id { store.cancelInteraction() }
        active = nil
    }
}
