import AppKit
import RecorderCore
import SwiftUI
import WebKit

/// Only a page assembled from bundled drawings and inert TitleDesign values is
/// eligible for this surface. Raw HTML templates use the isolated renderer.
struct TitleDesignSurface: NSViewRepresentable {
    let part: TitleTemplate.Motion
    let files: [String: Data]
    let still: String?
    let time: Double
    let selected: UUID?
    let aspect: Double
    let error: (String) -> Void

    struct Source: Equatable {
        var scene: TitleScene?
        var primary: Bool
        var images: Set<String>
        var still: String?
    }

    struct Frame {
        let part: TitleTemplate.Motion
        let selected: UUID?
        let aspect: Double
        let time: Double
    }

    func makeCoordinator() -> Driver { Driver() }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.setValue(false, forKey: "drawsBackground")
        web.navigationDelegate = context.coordinator
        context.coordinator.view = web
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {
        guard let design = part.design else { return }
        let source = Source(scene: design.scene, primary: part.primary, images: design.imageKeys, still: still)
        let frame = Frame(part: part, selected: selected, aspect: aspect, time: time)
        let driver = context.coordinator
        driver.report = error
        if driver.source != source {
            driver.source = source
            driver.load(part: part, design: design, photos: files, still: still)
        }
        driver.pending = frame
        driver.draw()
    }

    static func dismantleNSView(_ web: WKWebView, coordinator: Driver) {
        coordinator.generation += 1
        coordinator.loader?.cancel()
        coordinator.view = nil
        web.navigationDelegate = nil
        web.stopLoading()
    }

    @MainActor final class Driver: NSObject, WKNavigationDelegate {
        weak var view: WKWebView?
        var loader: Task<Void, Never>?
        var source: Source?
        var pending: Frame?
        var navigation: WKNavigation?
        var report: ((String) -> Void)?
        var generation = 0
        private var ready = false
        private var drawing = false

        func load(part: TitleTemplate.Motion, design: TitleDesign, photos: [String: Data], still: String?) {
            generation += 1
            ready = false
            drawing = false
            navigation = nil
            loader?.cancel()
            loader = Task { @MainActor [weak self] in
                do {
                    let html = try await Task.detached(priority: .userInitiated) {
                        let bytes = try design.page(duration: part.sourceLength, overlay: !part.primary, still: still, files: photos)
                        return HTMLMotionRenderer.isolatedHTML(String(decoding: bytes, as: UTF8.self))
                    }.value
                    guard !Task.isCancelled, let self else { return }
                    self.navigation = self.view?.loadHTMLString(html, baseURL: nil)
                } catch { if !Task.isCancelled { self?.report?(appErrorDescription(error)) } }
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard navigation === self.navigation else { return }
            ready = true
            draw()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            guard navigation === self.navigation else { return }
            report?(appErrorDescription(error))
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            source = nil
            ready = false
            report?(appLocalized("标题预览已中断，调整参数后重试。"))
        }

        // While the preview is drawing, replace the pending pose rather than
        // queuing every intermediate cursor or slider position.
        func draw() {
            guard ready, !drawing, let view, let next = pending, let design = next.part.design else { return }
            pending = nil
            let clip = next.part.clip
            var values = [String: String]()
            for (key, value) in clip.properties {
                switch value {
                case .string(let text): values[key] = text
                case .number(let n): values[key] = String(n)
                default: break
                }
            }
            let ratio = max(0.05, min(20, next.aspect))
            let w = min(1920, 1080 * ratio)
            let h = w / ratio
            let current = generation
            do {
                let json = String(decoding: try JSONEncoder().encode(design), as: UTF8.self)
                let arguments: [String: Any] = ["design": json, "params": values, "seconds": next.part.sourceLength,
                    "pose": next.time * clip.playbackRate + clip.timeOffset, "selected": next.selected?.uuidString ?? "",
                    "size": ["width": Int(w.rounded()), "height": Int(h.rounded())]]
                drawing = true
                view.callAsyncJavaScript("""
                    window.dogsc.design(JSON.parse(design), seconds, size, selected);
                    window.dogsc.params(params);
                    await window.dogsc.seek(pose);
                    return true;
                    """, arguments: arguments, in: nil, in: .page) { [weak self] result in
                        guard let self, self.generation == current else { return }
                        self.drawing = false
                        if case .failure(let error) = result { self.report?(appErrorDescription(error)) }
                        self.draw()
                    }
            } catch { report?(appErrorDescription(error)) }
        }
    }
}

struct TitleLayerHandle: View {
    let model: TitleWorkshopModel
    let layer: TitleDesign.Layer
    let size: CGSize
    @State private var origin: TitleDesign.Layer?
    @State private var hovering = false
    var selected: Bool { model.showsSelectionPose && model.selected == layer.id }

    var body: some View {
        let width = max(1, layer.width * size.width)
        let height = max(1, layer.height * size.height)
        ZStack {
            Rectangle().fill(.clear)
                .frame(width: max(width, 16), height: max(height, 14))
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    model.choose(layer.id)
                    if layer.kind == .text { model.textFocus = layer.key }
                }
                .simultaneousGesture(TapGesture().onEnded { model.choose(layer.id) })
                .gesture(drag(corner: nil))
                .onHover { hovering = $0 }
            if selected || hovering {
                Rectangle()
                    .strokeBorder(selected ? EditorTheme.accent : .white.opacity(0.8), lineWidth: 1)
                    .frame(width: width, height: height)
                    .allowsHitTesting(false)
            }
            if selected {
                ForEach(0..<4, id: \.self) { i in
                    let x: Double = i % 2 == 0 ? -1 : 1
                    let y: Double = i < 2 ? -1 : 1
                    Circle().fill(.white)
                        .overlay { Circle().strokeBorder(EditorTheme.accent, lineWidth: 1.5) }
                        .frame(width: 9, height: 9)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                        .highPriorityGesture(drag(corner: .init(x: x, y: y)))
                        .offset(x: x * width / 2, y: y * height / 2)
                }
            }
        }
        .rotationEffect(.degrees(layer.angle))
        .position(x: size.width * layer.x, y: size.height * layer.y)
        .accessibilityLabel(layer.label)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private func drag(corner: CGPoint?) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { movement in
                model.choose(layer.id)
                if origin == nil { model.continuousEdit(true) }
                let start = origin ?? layer
                origin = start
                let pose = start.dragged(by: movement.translation, in: size, corner: corner)
                model.changeLayer(layer.id, key: "frame") { $0 = pose }
            }.onEnded { _ in
                origin = nil
                model.continuousEdit(false)
            }
    }
}

extension TitleDesign.Layer {
    /// Resize about the opposite corner, translating global deltas into
    /// object space first. The image itself stays aspect-fitted by the page.
    func dragged(by delta: CGSize, in size: CGSize, corner: CGPoint?) -> Self {
        guard size.width > 0, size.height > 0 else { return self }
        var result = self
        var dx = delta.width, dy = delta.height
        if let corner {
            let theta = angle * .pi / 180, c = cos(theta), s = sin(theta)
            let ux = c * dx + s * dy, uy = c * dy - s * dx
            result.width = min(1, max(0.008, width + ux * corner.x / size.width))
            result.height = min(1, max(0.004, height + uy * corner.y / size.height))
            let dw = (result.width - width) * size.width * corner.x / 2
            let dh = (result.height - height) * size.height * corner.y / 2
            dx = dw * c - dh * s
            dy = dw * s + dh * c
        }
        result.x = min(1, max(0, x + dx / size.width))
        result.y = min(1, max(0, y + dy / size.height))
        return result
    }
}
