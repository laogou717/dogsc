import AppKit
import CoreImage
import RecorderCore
import SwiftUI

extension LensTexture {
    var label: String {
        switch self {
        case .none: appLocalized("原画")
        case .crt: appLocalized("CRT 显像管")
        case .vhs: appLocalized("VHS 录像带")
        case .fisheye: appLocalized("鱼眼")
        case .film: appLocalized("胶片")
        case .macro: appLocalized("RGB 微距")
        case .prism: appLocalized("棱镜折射")
        }
    }
}

extension RecorderProject {
    func shotLens(for selection: EditorSelection?) -> RecordingLens? {
        switch selection {
        case .zoom(let id):
            timeline.zoomClips.first { $0.id == id && $0.target == .recording }.map { recordingLens(for: $0) }
        case .screenMotion(let id):
            timeline.screenMotionClips.first { $0.id == id }.map { recordingLens(for: $0) }
        default: nil
        }
    }
}

extension ProjectTimeline {
    func localLens(for selection: EditorSelection) -> RecordingLens? {
        switch selection {
        case .zoom(let id): zoomClips.first { $0.id == id && $0.target == .recording }?.lensOverride
        case .screenMotion(let id): screenMotionClips.first { $0.id == id }?.lensOverride
        default: nil
        }
    }

    func localComponents(for selection: EditorSelection) -> LensComponents {
        var result = localLens(for: selection).map { $0.overrides ?? .all } ?? []
        if textureOverride(for: selection) != nil { result.insert(.texture) }
        return result
    }

    mutating func resetShot(_ selection: EditorSelection, fields: LensComponents) {
        forgetShotEffects(fields)
        let texture = fields.contains(.texture) ? nil : textureOverride(for: selection)
        if var local = localLens(for: selection) {
            let remaining = (local.overrides ?? .all).subtracting(fields)
            local.overrides = remaining
            setShotLens(remaining.isEmpty ? nil : local, for: selection)
        }
        setTexture(texture, for: selection)
    }

    mutating func setShotLens(_ value: RecordingLens?, for selection: EditorSelection) {
        switch selection {
        case .zoom(let id):
            guard let i = zoomClips.firstIndex(where: { $0.id == id && $0.target == .recording }) else { return }
            zoomClips[i].lensOverride = value
            if value == nil { zoomClips[i].textureOverride = nil }
        case .screenMotion(let id):
            guard let i = screenMotionClips.firstIndex(where: { $0.id == id }) else { return }
            screenMotionClips[i].lensOverride = value
            if value == nil { screenMotionClips[i].textureOverride = nil }
        default: break
        }
    }

    func textureOverride(for selection: EditorSelection) -> LensTextureSettings? {
        switch selection {
        case .zoom(let id): zoomClips.first { $0.id == id && $0.target == .recording }?.textureOverride
        case .screenMotion(let id): screenMotionClips.first { $0.id == id }?.textureOverride
        default: nil
        }
    }

    mutating func setTexture(_ value: LensTextureSettings?, for selection: EditorSelection) {
        switch selection {
        case .zoom(let id):
            if let i = zoomClips.firstIndex(where: { $0.id == id && $0.target == .recording }) {
                zoomClips[i].textureOverride = value
            }
        case .screenMotion(let id):
            if let i = screenMotionClips.firstIndex(where: { $0.id == id }) {
                screenMotionClips[i].textureOverride = value
            }
        default: break
        }
    }
}

@MainActor
func editorShotLensBinding(store: EditorStore, selection: EditorSelection,
                           actionName: String, onError: @escaping (String) -> Void) -> Binding<RecordingLens> {
    editorTimelineBinding(store: store, selection: selection, get: { _ in
        store.previewProject.shotLens(for: selection) ?? store.project.motion.lens
    }, set: { timeline, value in
        guard let old = store.previewProject.shotLens(for: selection) else { return }
        let changed = value.editedComponents(from: old)
        guard !changed.isEmpty else { return }
        if !changed.isDisjoint(with: [.focus, .vignette]) {
            let defaults = timeline.shotCreationLens ?? store.openingShotEffects ?? RecordingLens()
            timeline.shotCreationLens = defaults.updatingShotDefaults(from: value, fields: changed)
        }
        var local = value
        local.overrides = (timeline.localLens(for: selection).map { $0.overrides ?? .all } ?? []).union(changed)
        timeline.setShotLens(local, for: selection)
        if changed.contains(.texture) { timeline.setTexture(value.textureSettings, for: selection) }
    }, actionName: actionName, onError: onError)
}

@MainActor
func editorShotTextureBinding(store: EditorStore, selection: EditorSelection,
                              onError: @escaping (String) -> Void) -> Binding<LensTextureSettings> {
    editorTimelineBinding(store: store, selection: selection, get: { _ in
        (store.previewProject.shotLens(for: selection) ?? store.project.motion.lens).textureSettings
    }, set: { timeline, value in
        timeline.setTexture(value, for: selection)
    }, actionName: "切换镜头质感", onError: onError)
}

extension EditorStore {
    /// A one-off copy to the existing screen shots. Later edits stay local.
    func applyTextureToAllShots(_ value: LensTextureSettings) throws {
        var timeline = project.timeline
        for i in timeline.zoomClips.indices where timeline.zoomClips[i].target == .recording {
            timeline.zoomClips[i].textureOverride = value
        }
        for i in timeline.screenMotionClips.indices {
            timeline.screenMotionClips[i].textureOverride = value
        }
        try replaceTimeline(with: timeline, actionName: "应用到全部运镜")
    }
}

extension EditorInspectorView {
    func lensTextureControls(target: ScreenEffectTarget, lens: Binding<RecordingLens>) -> some View {
        let settings: Binding<LensTextureSettings>
        let isShot: Bool
        if case .shot(let selection) = target {
            isShot = true
            settings = editorShotTextureBinding(store: editorStore, selection: selection, onError: onError)
        } else {
            isShot = false
            settings = lens.textureSettings
        }
        let command = target.command
        let current = settings.wrappedValue
        let timeline = editorStore.previewProject.timeline
        let zooms = timeline.zoomClips.filter { $0.target == .recording }
        let spatial = timeline.screenMotionClips
        let uniform = zooms.allSatisfy { $0.textureOverride == current }
            && spatial.allSatisfy { $0.textureOverride == current }
        return EditorInspectorSection("镜头质感", icon: .lens, detail: current.style == .none ? appLocalized("无质感") : current.style.label) {
            EditorLensTexturePicker(selection: settings.style, mediaSession: mediaSession, time: playbackTime,
                                    pausedImage: playbackController.pausedScreenImage)
            if current.style != .none {
                if current.style == .macro {
                    Text(appLocalized("焦点附近保持清晰，向外逐渐显出 RGB 像素。"))
                        .font(EditorTypography.helper).foregroundStyle(EditorTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                sliderRow("质感强度", value: settings.strength, resetValue: RecordingLens().textureSettings.strength, range: 0...1, interactionScope: command, format: .percent)
                if current.style == .crt {
                    sliderRow("扫描线", value: settings.scanlineStrength, resetValue: RecordingLens().textureSettings.scanlineStrength, range: 0...1, interactionScope: command, format: .percent)
                }
                Button { settings.style.wrappedValue = .none } label: {
                    Text(appLocalized("移除质感")).font(EditorTypography.controlLabel)
                        .foregroundStyle(EditorTheme.focus)
                }
                .buttonStyle(.editorToolbarPress)
                .accessibilityIdentifier("editor.motion.texture.none")
            }
            if isShot, zooms.count + spatial.count > 1 {
                Button {
                    do { try editorStore.applyTextureToAllShots(settings.wrappedValue) }
                    catch { onError(error.localizedDescription) }
                } label: {
                    EditorSymbolLabel(uniform ? "已应用到全部运镜" : "应用到全部运镜", systemImage: "square.stack.3d.up")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.editorQuiet)
                .disabled(uniform)
                .accessibilityIdentifier("editor.motion.texture.applyAll")
                .help(appLocalized("只复制质感设置到已有的屏幕缩放和屏幕 3D，可撤销。"))
            }
        }
    }
}

struct EditorLensTexturePicker: View {
    @Binding var selection: LensTexture
    let mediaSession: EditorMediaSession
    let time: TimeInterval
    let pausedImage: NSImage?
    @State private var source: CGImage?

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 10) {
            ForEach(LensTexture.allCases.filter { $0 != .none }, id: \.self) { look in
                let selected = look == selection
                Button {
                    selection = selected ? .none : look
                } label: {
                    TextureTile(look: look, frame: source, selected: selected)
                }
                .buttonStyle(.editorToolbarPress)
                .accessibilityIdentifier("editor.motion.texture." + look.rawValue)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help(selected ? appLocalized("再次点按恢复原画") : look.label)
            }
        }
        .task(id: time) {
            // One small decode for the entire gallery. Never move the playhead
            // or write the hovered look into the project's undo history.
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled else { return }
            let frame = await mediaSession.thumbnail(atOutputTime: time, maximumSize: CGSize(width: 420, height: 256))
            guard !Task.isCancelled else { return }
            source = frame ?? pausedImage?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
    }
}

private struct TextureTile: View {
    let look: LensTexture
    let frame: CGImage?
    let selected: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.editorIsActive) private var active
    @State private var hovered = false
    @State private var preview: CGImage?
    private struct Request: Equatable {
        let image: ObjectIdentifier?
        let moving: Bool
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let request = Request(image: frame.map(ObjectIdentifier.init), moving: hovered && active && !reduceMotion)
        VStack(spacing: 5) {
            ZStack {
                EditorTheme.inset
                if let preview {
                    Image(decorative: preview, scale: 2).resizable().scaledToFill()
                } else {
                    AppLineIcon(kind: .image, size: 18).foregroundStyle(EditorTheme.tertiaryText)
                }
            }
            .frame(maxWidth: .infinity)
            .aspectRatio(1.65, contentMode: .fit)
            .clipShape(shape)
            .overlay(shape.strokeBorder(selected ? EditorTheme.focus : EditorTheme.hairline, lineWidth: selected ? 2 : 1))
            .overlay(alignment: .topTrailing) {
                if selected {
                    AppLineIcon(kind: .check, size: 10).foregroundStyle(.white)
                        .frame(width: 16, height: 16).background(EditorTheme.focus, in: Circle()).padding(4)
                }
            }
            Text(look.label).font(EditorTypography.caption).lineLimit(1).minimumScaleFactor(0.85)
                .foregroundStyle(selected ? EditorTheme.focus : EditorTheme.secondaryText)
        }
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .task(id: request) {
            guard let frame else { preview = nil; return }
            let start = Date()
            repeat {
                let elapsed = request.moving ? Date().timeIntervalSince(start) : 0
                let image = await TexturePreview.render(frame, look: look, time: elapsed)
                guard !Task.isCancelled else { return }
                preview = image
                if !request.moving { break }
                try? await Task.sleep(for: .milliseconds(65))
            } while !Task.isCancelled
        }
    }
}

private enum TexturePreview {
    static let context = CIContext(options: [.cacheIntermediates: false])

    static func render(_ frame: CGImage, look: LensTexture, time: Double) async -> CGImage? {
        let rect = CGRect(x: 0, y: 0, width: 198, height: 120)
        let phase = 0.5 - 0.5 * cos(time * 2.8)
        let zoom = 1.12 + phase * 0.38
        let scale = zoom * max(rect.width / CGFloat(frame.width), rect.height / CGFloat(frame.height))
        let input = CIImage(cgImage: frame).transformed(by: CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
            tx: rect.midX - CGFloat(frame.width) * scale / 2, ty: rect.midY - CGFloat(frame.height) * scale / 2))
        let result = ScreenOpticsRenderer.texture(look, input: input.cropped(to: rect), extent: rect,
            center: CIVector(x: rect.midX, y: rect.midY), amount: 0.8, time: time, magnification: zoom)
        return context.createCGImage(result, from: rect)
    }
}
