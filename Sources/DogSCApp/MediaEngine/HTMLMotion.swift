import AppKit
import CoreImage
import RecorderCore
import UniformTypeIdentifiers
import WebKit

/// EDT-069 (trial): DogSC HTML Motion — a web page the AI writes, rendered
/// frame by frame. Frames are a pure function of time: every CSS/Web
/// animation is paused and set to the clip time before each snapshot, and
/// pages that animate in script implement `window.dogsc.seek(t)`.
///
/// Editable fields are declared in the page itself:
///
///     <script type="application/json" id="dogsc-params">
///       { "标题": "Kimi K3.1", "主色": "#C4633F" }
///     </script>
///
/// and used through CSS variables `--标题`/`--主色` (each param becomes
/// `--name` on :root) or `data-param="标题"` on an element (its text). The
/// DogSC inspector shows them; edits re-render immediately.
enum HTMLMotion {
    static func isHTMLMotion(_ path: String) -> Bool {
        let lower = path.lowercased()
        return lower.hasSuffix(".dmhtml") || lower.hasSuffix(".html")
    }

    /// Keep a placement's soundtrack portable alongside its HTML asset.
    static func placementSound(at path: String, override: URL?) throws -> VisualClipSound? {
        if let override {
            let portable = ProjectFiles.portable(override.path)
            if !portable.hasPrefix("/") { return VisualClipSound(path: portable) }
            guard let package = ProjectFiles.package else { throw CocoaError(.fileNoSuchFile) }
            let folder = package.appendingPathComponent("Inserted", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appendingPathComponent("sound-" + UUID().uuidString).appendingPathExtension(override.pathExtension)
            try FileManager.default.copyItem(at: override, to: copy)
            return VisualClipSound(path: ProjectFiles.portable(copy.path))
        }
        guard isHTMLMotion(path),
              let html = try? String(contentsOf: ProjectFiles.url(path), encoding: .utf8),
              let score = try MotionSoundScore.read(in: html) else { return nil }
        guard let package = ProjectFiles.package else { throw CocoaError(.fileNoSuchFile) }
        return try VisualClipSound(path: ProjectFiles.portable(score.file(in: package).path), volume: MotionSoundScore.defaultVolume)
    }

    /// Fields the page declares, in declaration order where possible.
    /// Read once per file version: every frame and every inspector redraw
    /// asks, and reading the page from disk each time cost playback frames.
    static func declaredParams(path: String) -> [(name: String, value: MotionParam)] {
        if let fresh = ParamsCache.shared.getRecent(path, maxAge: 0.5) { return fresh }
        let modified = (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate ?? .distantPast
        if let hit = ParamsCache.shared.get(path, modified) { return hit }
        let html = try? String(contentsOfFile: path, encoding: .utf8)
        let value = html.map { declaredParams(in: $0) } ?? []
        ParamsCache.shared.set(path, modified, value)
        return value
    }

    private final class ParamsCache: @unchecked Sendable {
        static let shared = ParamsCache()
        private let lock = NSLock()
        private var entries: [String: (modified: Date, checkedAt: CFTimeInterval, params: [(name: String, value: MotionParam)])] = [:]
        func getRecent(_ path: String, maxAge: CFTimeInterval) -> [(name: String, value: MotionParam)]? {
            let now = CACurrentMediaTime()
            lock.lock(); defer { lock.unlock() }
            guard let entry = entries[path], now - entry.checkedAt < maxAge else { return nil }
            return entry.params
        }
        func get(_ path: String, _ modified: Date) -> [(name: String, value: MotionParam)]? {
            let now = CACurrentMediaTime()
            lock.lock(); defer { lock.unlock() }
            guard var entry = entries[path], entry.modified == modified else { return nil }
            entry.checkedAt = now
            entries[path] = entry
            return entry.params
        }
        func set(_ path: String, _ modified: Date, _ value: [(name: String, value: MotionParam)]) {
            let now = CACurrentMediaTime()
            lock.lock(); defer { lock.unlock() }
            entries[path] = (modified, now, value)
        }
    }

    static func declaredParams(in html: String) -> [(name: String, value: MotionParam)] {
        guard let json = paramsJSON(in: html),
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        // Keep the author's order by reading key positions in the JSON text.
        let keys = object.keys.sorted { (json.range(of: "\"\($0)\"")?.lowerBound ?? json.endIndex)
            < (json.range(of: "\"\($1)\"")?.lowerBound ?? json.endIndex) }
        return keys.compactMap { key in
            switch object[key] {
            case let b as Bool where CFGetTypeID(b as CFTypeRef) == CFBooleanGetTypeID(): (key, .boolean(b))
            case let n as NSNumber: (key, .number(n.doubleValue))
            case let s as String: (key, .string(s))
            default: nil
            }
        }
    }

    static func paramsJSON(in html: String) -> String? {
        guard let tag = html.range(of: "id=\"dogsc-params\""),
              let open = html[tag.upperBound...].range(of: ">"),
              let close = html[open.upperBound...].range(of: "</script>") else { return nil }
        return String(html[open.upperBound..<close.lowerBound])
    }

    /// Duration declared as `<meta name="dogsc-duration" content="3">`.
    static func declaredDuration(path: String) -> Double? {
        guard let html = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        return declaredDuration(in: html)
    }

    static func declaredDuration(in html: String) -> Double? {
        guard let tag = html.range(of: "name=\"dogsc-duration\""),
              let content = html[tag.upperBound...].range(of: "content=\""),
              let end = html[content.upperBound...].range(of: "\"") else { return nil }
        guard let seconds = Double(html[content.upperBound..<end.lowerBound]), seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }

    static func cameraSlot(in html: String) -> MotionCameraSlot? {
        try? declaredCameraSlot(in: html)
    }

    /// Keep old files readable, but reject an unusable declaration when authoring.
    static func declaredCameraSlot(in html: String) throws -> MotionCameraSlot? {
        guard let range = try MotionSoundScore.jsonRange(id: "dogsc-camera-slot", in: html) else { return nil }
        guard let slot = try? JSONDecoder().decode(MotionCameraSlot.self, from: Data(html[range].utf8)),
              slot.isValid else {
            throw NSError(domain: "DogSC.HTMLMotion", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "Invalid dogsc-camera-slot. Check source (camera or mainTrack), normalized x/y/width/height, aspect, radius (0–0.5), and aboveGraphics."])
        }
        return slot
    }

    static func cameraSlot(at path: String) -> MotionCameraSlot? {
        guard isHTMLMotion(path), let html = try? String(contentsOfFile: ProjectFiles.resolve(path), encoding: .utf8) else { return nil }
        return cameraSlot(in: html)
    }

    /// EDT-071: the pixel size a main-track motion is drawn at — the screen
    /// frame it fills (the whole canvas when full screen).
    nonisolated static func insertedPixelSize(_ scene: FrameScene) -> CGSize {
        let rect = scene.screen.finalRect
        let w = rect.width > 2 ? rect.width : scene.canvasSize.width
        let h = rect.height > 2 ? rect.height : scene.canvasSize.height
        return CGSize(width: max(w.rounded(), 2), height: max(h.rounded(), 2))
    }

    /// A main-track motion frame, on the frame grid like overlay motions.
    @MainActor
    static func insertedImage(_ scene: FrameScene, frameRate: Int, pixelSize: CGSize? = nil) async -> CIImage? {
        guard let motion = scene.insertedMotion else { return nil }
        let fps = Double(max(frameRate, 1))
        let time = (motion.localTime * fps + 1e-6).rounded(.down) / fps
        return await image(path: ProjectFiles.resolve(motion.sourcePath), properties: motion.properties, time: time,
                           pixelSize: pixelSize ?? insertedPixelSize(scene), edits: motion.elementEdits)
    }

    @MainActor
    static func image(path: String, properties: [String: AnimationPropertyValue], time: Double, pixelSize: CGSize,
                      edits: [String: MotionElementEdit] = [:]) async -> CIImage? {
        await HTMLMotionRenderer.shared.frame(path: path, properties: properties, time: time, pixelSize: pixelSize, edits: edits)
    }

    /// EDT-073: the page's editable elements at `time`, in viewport CSS px.
    @MainActor
    static func elements(path: String, properties: [String: AnimationPropertyValue], time: Double, canvas: CGSize,
                         edits: [String: MotionElementEdit]) async -> [MotionElement] {
        await HTMLMotionRenderer.shared.elements(path: path, properties: properties, time: time, canvas: canvas, edits: edits)
    }
}

/// EDT-073: one element of an HTML motion the user can pick on the canvas.
struct MotionElement: Identifiable, Equatable {
    /// Stable key: the element's id, its data-param, or its position in the page.
    let id: String
    /// What the user sees in the list: data-name, data-param, id or its text.
    let name: String
    let text: String?
    /// text, image, shape or box — which controls the inspector offers.
    var kind: String = "box"
    /// Current text colour and fill as #RRGGBB, when it has one.
    var color: String? = nil
    var fill: String? = nil
    var fontFamily: String? = nil
    var fontWeight: Int? = nil
    /// The element's box at this moment, including any edit, in viewport px.
    let frame: CGRect
    /// The page's CSS viewport (frames are relative to it).
    let viewport: CGSize
}

/// One export owns its pages; preview and inspector work never shares them.
@MainActor
final class ExportHTMLMotionSession {
    private var renderer: HTMLMotionRenderer?
    private var motionQueue: TimelineMotionQueue?
    private var previewFrames: Range<Int>?
    private let activity: TimelineMotionQueue.Load?
    private let pacer: ExportPreparationPacer?
    private let cache: PreparedMotionCache?
    private let cachedOnly: Bool
    private var serialPaths = Set<String>()
    private final class VerifiedPage {
        let page: TimelineMotionQueue.Page
        let layerID: UUID?
        let document: PreparedMotionDocument
        var reference: HTMLMotionReference?

        init(_ page: TimelineMotionQueue.Page, layerID: UUID?, document: PreparedMotionDocument) {
            self.page = page
            self.layerID = layerID
            self.document = document
        }
    }
    private var prepared = [VerifiedPage]()
    private var changingViewport = [UUID?: String]()
    private var exactRenderer: HTMLMotionRenderer?
    private var closed = false
    let verifyResources: Bool
    nonisolated init(verifyResources: Bool = false, activity: TimelineMotionQueue.Load? = nil,
                     pacer: ExportPreparationPacer? = nil, cache: PreparedMotionCache? = nil, cachedOnly: Bool = false) {
        self.verifyResources = verifyResources || cachedOnly
        self.activity = activity
        self.pacer = pacer
        self.cache = cache
        self.cachedOnly = cachedOnly
    }

    /// The job passes a contiguous interval in the page's local 60 Hz clock.
    /// A new cut, hole in the selection or unavailable page ends speculation.
    func preparePreview(_ frames: Range<Int>, page: TimelineMotionQueue.Page?) {
        guard !closed, !Task.isCancelled else { return }
        motionQueue?.close()
        motionQueue = nil
        previewFrames = frames
        if let activity, let page {
            motionQueue = TimelineMotionQueue(page: page, frames: frames, activity: activity)
            motionQueue?.schedule()
        }
    }

    func frame(path: String, properties: [String: AnimationPropertyValue], time: Double,
               pixelSize: CGSize, edits: [String: MotionElementEdit]) async -> CIImage? {
        let page = TimelineMotionQueue.Page(path: path, properties: properties, size: pixelSize, edits: edits)
        guard let picture = await capture(page, time: time) else { return nil }
        return picture.image(raster: picture.bitmap.map { CIImage(cgImage: $0) }, size: pixelSize)
    }

    private let surfaces = MotionPreviewSurfaces()

    func layer(path: String, properties: [String: AnimationPropertyValue], time: Double,
               pixelSize: CGSize, edits: [String: MotionElementEdit],
               checkOpacity: Bool, mainTrack: Bool = false,
               run: TimelineMotionQueue.Run? = nil,
               didCapture: () -> Void = {}) async -> (image: CIImage, opaque: Bool, buffer: CVPixelBuffer?)? {
        let page = TimelineMotionQueue.Page(path: path, properties: properties, size: pixelSize, edits: edits)
        guard let picture = await capture(page, time: time, mainTrack: mainTrack, run: run) else { return nil }
        didCapture()
        guard let bitmap = picture.bitmap else {
            guard let image = picture.image(raster: nil, size: pixelSize) else { return nil }
            return (image, checkOpacity && picture.reference?.opaque == true, picture.reference?.upload?.buffer)
        }
        // Upload the immutable bitmap outside WebKit and the submission queue.
        // Reuse that same read for the full alpha check, including the edges.
        let upload = await Task.detached(priority: .userInitiated) { [surfaces] in
            surfaces.upload(bitmap, checkOpacity: checkOpacity && picture.originY == nil)
        }.value
        guard !closed, !Task.isCancelled,
              let image = picture.image(raster: upload?.image ?? CIImage(cgImage: bitmap), size: pixelSize) else { return nil }
        return (image, upload?.opaque == true, upload?.buffer)
    }

    private func capture(_ page: TimelineMotionQueue.Page, time: Double, mainTrack: Bool = false,
                         run: TimelineMotionQueue.Run? = nil) async -> HTMLMotionCapture? {
        guard !closed, !Task.isCancelled else { return nil }
        if cachedOnly {
            // A changed page, seek, or eviction must never start a browser
            // while the monitor is playing. Retry the section at idle.
            guard let cache, let run, time == Double(run.frames.lowerBound) / Double(run.rate),
                  let entry = await verifiedPage(page, layerID: run.layerID), !closed, !Task.isCancelled,
                  let hit = cache.lookup(.init(source: entry.document.source, rate: run.rate,
                                                frame: run.frames.lowerBound)) else { return nil }
            return await Task.detached(priority: .utility) { hit.decode() }.value
        }
        if mainTrack, let activity, let frames = previewFrames {
            let frame = Int((time * Double(TimelinePreviewRange.fps)).rounded())
            if motionQueue == nil && frame == frames.lowerBound {
                motionQueue = TimelineMotionQueue(page: page, frames: frames, activity: activity)
            }
            if let motionQueue, motionQueue.accepts(page, frame: frame),
               let picture = await motionQueue.take() {
                return picture
            }
            guard !closed, !Task.isCancelled else { return nil }
            // A worker can be retired by WebKit under load. Retry this exact
            // request on a single verified page, as for a changed viewport.
            motionQueue?.close()
            motionQueue = nil
            previewFrames = nil
        } else if let run, time == Double(run.frames.lowerBound) / Double(run.rate),
                  activity == nil || !run.isPrimary {
            if let picture = await exportFrame(page, time: time, run: run) { return picture }
        } else if activity == nil, run?.isPrimary != false {
            motionQueue?.close()
            motionQueue = nil
        }
        guard !closed, !Task.isCancelled else { return nil }
        let renderer = self.renderer ?? HTMLMotionRenderer(tracksFileModifications: false, maxCachedPages: 4,
                                                         verifyResources: verifyResources)
        self.renderer = renderer
        return await renderer.capture(path: page.path, properties: page.properties, time: time,
                                      pixelSize: page.size, edits: page.edits, preview: false,
                                      allowBands: false, allowNativeCanvas: true)
    }

    private func exportFrame(_ page: TimelineMotionQueue.Page, time: Double,
                             run: TimelineMotionQueue.Run) async -> HTMLMotionCapture? {
        let first = run.frames.lowerBound
        if run.isPrimary, motionQueue?.accepts(page, frame: first, rate: run.rate) != true {
            motionQueue?.close()
            motionQueue = nil
        }
        guard let entry = await verifiedPage(page, layerID: run.layerID),
              !closed, !Task.isCancelled else { return nil }
        if run.isPrimary {
            if motionQueue == nil, run.frames.count >= 4 {
                motionQueue = TimelineMotionQueue(page: page, frames: run.frames, rate: run.rate,
                                                  cache: cache, document: entry.document) { [pacer] in
                    guard let pacer else { return .idle }
                    return pacer.budget() == .idle && !pacer.checkpointRequested ? .idle : .interacting
                }
            }
            if let motionQueue {
                if let picture = await motionQueue.take() { return picture }
                // Retry on the original renderer without caching unverified pixels.
                motionQueue.close()
                self.motionQueue = nil
                serialPaths.insert(page.path)
                return nil
            }
        }
        // Secondary, short and retimed layers share one bounded renderer.
        // They never evict another layer's lookahead or open a pool per clip.
        let key = PreparedMotionCache.Key(source: entry.document.source, rate: run.rate, frame: first)
        if let hit = cache?.lookup(key),
           let decoded = await Task.detached(priority: .userInitiated, operation: { hit.decode() }).value {
            return decoded
        }
        guard !closed, !Task.isCancelled else { return nil }
        let renderer = exactRenderer ?? HTMLMotionRenderer(tracksFileModifications: false, maxCachedPages: 3,
                                                          orderedWindows: false, verifyResources: true)
        exactRenderer = renderer
        guard let picture = await renderer.capture(path: page.path, properties: page.properties, time: time,
            pixelSize: page.size, edits: page.edits, preview: false, allowBands: true,
            reference: entry.reference, allowNativeCanvas: true, document: entry.document),
              !closed, !Task.isCancelled else {
            serialPaths.insert(page.path)
            return nil
        }
        if !PreparationMemoryPressure.shared.active, entry.reference == nil {
            entry.reference = picture.immutableReference(for: page.size)
        }
        cache?.offer(picture, for: key)
        return picture
    }

    private func verifiedPage(_ page: TimelineMotionQueue.Page, layerID: UUID?) async -> VerifiedPage? {
        guard !serialPaths.contains(page.path), changingViewport[layerID] != page.path else { return nil }
        if PreparationMemoryPressure.shared.active {
            for entry in prepared { entry.reference = nil }
        }
        if let index = prepared.firstIndex(where: { $0.page == page && $0.layerID == layerID }) {
            let entry = prepared.remove(at: index)
            prepared.append(entry)
            return entry
        }
        // Detect a zoom on this placement only. The same file can be used
        // simultaneously at a different size, with different edits.
        if prepared.contains(where: { $0.layerID == layerID && $0.page.path == page.path && $0.page.size != page.size }) {
            changingViewport[layerID] = page.path
            return nil
        }
        guard let document = await Task.detached(operation: { PreparedMotionDocument(page) }).value else {
            serialPaths.insert(page.path)
            return nil
        }
        guard !closed, !Task.isCancelled else { return nil }
        let entry = VerifiedPage(page, layerID: layerID, document: document)
        if prepared.count >= 4 { prepared.removeFirst() }
        prepared.append(entry)
        return entry
    }

    func close() {
        closed = true
        prepared.removeAll()
        exactRenderer?.close()
        exactRenderer = nil
        previewFrames = nil
        motionQueue?.close()
        motionQueue = nil
        renderer?.close()
        renderer = nil
    }
}

/// One off-screen web view per file (kept warm), driven by explicit seeks.
@MainActor
final class HTMLMotionRenderer: NSObject, WKNavigationDelegate {
    nonisolated static func isolatedHTML(_ html: String) -> String {
        let policy = #"<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; font-src data:; base-uri 'none'; form-action 'none'">"#
        var document = html
        let afterDoctype = document.range(of: #"(?i)^\s*<!doctype\s+html[^>]*>"#, options: .regularExpression)?.upperBound
        let index = afterDoctype ?? document.startIndex
        if document[index...].hasPrefix(policy) { return html }
        document.insert(contentsOf: policy, at: index)
        return document
    }

    static let shared = HTMLMotionRenderer(maxCachedPages: 8, orderedWindows: false)

    private final class Page {
        let web: WKWebView
        let window: NSWindow
        var loaded = false
        var waiters: [CheckedContinuation<Void, Never>] = []
        var appliedProperties = ""
        var appliedPropertiesValue: [String: AnimationPropertyValue]?
        var appliedEdits: String?
        var appliedEditsValue: [String: MotionElementEdit]?
        var viewport: CGSize
        var modified: Date
        // Verified exports pin both the page and its declared defaults to
        // the same bytes, even when a replacement preserves the file date.
        var documentDigest: Data?
        var documentParams: [(name: String, value: MotionParam)]?
        // Reservations cover both navigation and the handoff to acquire().
        // A loaded page may still have clients waiting to resume on MainActor.
        var reservations = 0
        var busy = false
        var splitApplied = false
        var confirmedSolidPicture = false
        var lastPicturePaint = -Double.infinity
        var retired = false
        var startedDocument = false
        var blockedNavigation = false
        var queue: [CheckedContinuation<Void, Never>] = []
        init(web: WKWebView, window: NSWindow, viewport: CGSize, modified: Date) {
            self.web = web; self.window = window; self.viewport = viewport; self.modified = modified
        }
    }

    private let tracksFileModifications: Bool
    private let maxCachedPages: Int
    private let idleSurfaceSource: HTMLMotionRenderer?
    private let orderedWindows: Bool
    private let reviewOnly: Bool
    private let verifyResources: Bool
    private var waitingForSpace: [CheckedContinuation<Void, Never>] = []
    private var generation: UInt64 = 0
    var cachedPageCount: Int { pages.count }
    private var pages: [String: Page] = [:]
    private var pageAccessOrder: [String] = []

    init(tracksFileModifications: Bool = true, maxCachedPages: Int = 1,
         idleSurfaceSource: HTMLMotionRenderer? = nil, orderedWindows: Bool = true, reviewOnly: Bool = false,
         verifyResources: Bool = false) {
        self.orderedWindows = orderedWindows
        self.reviewOnly = reviewOnly
        self.verifyResources = verifyResources
        self.idleSurfaceSource = idleSurfaceSource
        self.tracksFileModifications = tracksFileModifications
        self.maxCachedPages = max(1, maxCachedPages)
        super.init()
    }

    private func acquire(_ page: Page) async {
        page.reservations -= 1
        guard !page.retired else { return }
        if page.busy {
            await withCheckedContinuation { page.queue.append($0) }
        } else {
            page.busy = true
        }
    }

    private func release(_ page: Page) {
        if page.queue.isEmpty {
            page.busy = false
            if page.reservations == 0 { notifySpaceAvailable() }
        } else {
            // Transfer ownership directly. Clearing busy before the resumed
            // waiter runs lets a newcomer interleave seek and snapshot.
            page.queue.removeFirst().resume()
        }
    }

    private func configureViewport(_ page: Page, size: CGSize) {
        guard page.viewport != size else { return }
        page.viewport = size
        page.window.setContentSize(size)
        page.web.frame = CGRect(origin: .zero, size: size)
        page.appliedProperties = ""
        page.appliedPropertiesValue = nil
        page.appliedEdits = nil
        page.appliedEditsValue = nil
    }

    private func retire(_ page: Page) {
        page.retired = true
        page.web.navigationDelegate = nil
        page.web.stopLoading()
        page.window.close()
        let waiting = page.waiters + page.queue
        page.waiters = []
        page.queue = []
        waiting.forEach { $0.resume() }
    }

    func close() {
        generation &+= 1
        let waiting = waitingForSpace
        waitingForSpace.removeAll()
        waiting.forEach { $0.resume() }
        let retired = Array(pages.values)
        pages.removeAll()
        pageAccessOrder.removeAll()
        retired.forEach(retire)
    }

    /// Pages are laid out in CSS pixels on a viewport with the canvas's own
    /// aspect, 1080 CSS px on the short side (1920×1080 for 16:9, 1080×1920
    /// for 9:16), and rasterised at the real output size — so 4K and 5K
    /// renders are drawn sharp, not scaled up.
    nonisolated static func viewport(for canvas: CGSize) -> CGSize {
        let w = max(canvas.width, 2), h = max(canvas.height, 2)
        let scale = 1080 / min(w, h)
        return CGSize(width: (w * scale).rounded(), height: (h * scale).rounded())
    }

    func frame(path: String, properties: [String: AnimationPropertyValue], time: Double, pixelSize: CGSize,
               edits: [String: MotionElementEdit] = [:]) async -> CIImage? {
        guard let bitmap = await snapshot(path: path, properties: properties, time: time, pixelSize: pixelSize,
                                          edits: edits, preview: false) else { return nil }
        return Self.fitted(bitmap, to: pixelSize)
    }

    func snapshot(path: String, properties: [String: AnimationPropertyValue], time: Double, pixelSize: CGSize,
                  edits: [String: MotionElementEdit], preview: Bool, allowNativeCanvas: Bool = false) async -> CGImage? {
        await capture(path: path, properties: properties, time: time, pixelSize: pixelSize,
                      edits: edits, preview: preview, allowBands: false, allowNativeCanvas: allowNativeCanvas)?.bitmap
    }

    // Check every seek, including transparent, unchanged and partial frames.
    // Keep the page reserved until the check has finished.
    private func resourcesAreEmbedded(_ page: Page) async -> Bool {
        guard !page.retired, !page.blockedNavigation,
              let valid = try? await page.web.callAsyncJavaScript("""
                    // A relative file can fail before WebKit reports a CSP violation.
                    return window.__dogscEmbedded === true && !document.querySelector(
                      '[src]:not([src^="data:" i]):not([src^="#"]), [srcset], [poster]:not([poster^="data:" i]),' +
                      '[href]:not([href^="data:" i]):not([href^="#"])'
                    );
                    """, contentWorld: .defaultClient) else { return false }
        return valid as? Bool == true && !page.retired && !page.blockedNavigation
    }

    func capture(path: String, properties: [String: AnimationPropertyValue], time: Double, pixelSize: CGSize,
                 edits: [String: MotionElementEdit], preview: Bool, allowBands: Bool,
                 reference: HTMLMotionReference? = nil, allowNativeCanvas: Bool = false,
                 document: PreparedMotionDocument? = nil) async -> HTMLMotionCapture? {
        guard let page = await page(for: path, viewport: Self.viewport(for: pixelSize), document: document) else { return nil }
        // One frame at a time per page: seek and snapshot must not interleave.
        await acquire(page)
        defer { release(page) }
        guard !Task.isCancelled, !page.retired else { return nil }
        configureViewport(page, size: Self.viewport(for: pixelSize))
        // Every declared field is written each time (the page's own value
        // when the user has not set one), so clearing a field restores it.
        await prepare(page, path: path, properties: properties, edits: edits)
        let picture = await capturePrepared(page, time: time, pixelSize: pixelSize, preview: preview,
                                            allowBands: allowBands, reference: reference, allowNativeCanvas: allowNativeCanvas)
        if verifyResources, !(await resourcesAreEmbedded(page)) { return nil }
        guard !Task.isCancelled, !page.retired else { return nil }
        return picture
    }

    private func capturePrepared(_ page: Page, time: Double, pixelSize: CGSize, preview: Bool,
                                 allowBands: Bool, reference: HTMLMotionReference?,
                                 allowNativeCanvas: Bool) async -> HTMLMotionCapture? {
        let nativeWidth: CGFloat
        let pictures: [CGRect]
        let bandEligible = allowBands && pixelSize.width * pixelSize.height >= 1_920 * 1_080
            && pixelSize.width.rounded() == pixelSize.width && pixelSize.height.rounded() == pixelSize.height
            && pixelSize.width * page.viewport.height == pixelSize.height * page.viewport.width
        // Only bypass WebKit upscaling for a 1:1 raster filling the exact viewport.
        // Measuring a dirty region never opts export into preview resolution.
        let canUseCanvas = allowNativeCanvas && pixelSize.width > page.viewport.width
            && pixelSize.width * page.viewport.height == pixelSize.height * page.viewport.width
        let viewport = CGRect(origin: .zero, size: page.viewport)
        var region = viewport
        var layout: HTMLMotionLayout?
        var base: HTMLMotionReference?
        do {
            let value = try await page.web.callAsyncJavaScript("""
            \(Self.seekScript)
            document.body && document.body.offsetHeight;
            const picture = await window.__dogscElementEdits?.pictureState?.();
            if (picture) return picture;
            if (!(preview || nativeCanvas || checkBand) || !document.body) return 0;
            // Only a single, full-viewport bitmap is safe to resample on
            // the GPU. Text, DOM, CSS effects and mixed pages stay native.
            const body = document.body, canvas = body.querySelector(':scope > canvas');
            if (!canvas && checkBand) {
                // Measure after the seek, in this same IPC. Unknown paint,
                // effects or a complex tree always use the full viewport.
                try {
                    \(HTMLMotionLayout.measurePreviewPaint)
                } catch { return 0; }
            }
            if (!canvas || canvas.width < 2 || canvas.height < 2) return 0;
            for (const n of body.childNodes) {
                if (n === canvas || n.nodeType === 8 || n.nodeType === 3 && !n.textContent.trim()) continue;
                if (n.nodeName !== 'SCRIPT' && n.nodeName !== 'STYLE') return 0;
            }
            const r = canvas.getBoundingClientRect();
            if (r.left !== 0 || r.top !== 0 || r.width !== innerWidth || r.height !== innerHeight) return 0;
            if (nativeCanvas && (canvas.width !== innerWidth || canvas.height !== innerHeight ||
                body.shadowRoot || document.documentElement.childElementCount !== 2 ||
                document.getAnimations().length || document.querySelector('iframe,video,svg'))) return 0;
            for (const node of [canvas, body, document.documentElement]) {
                const s = getComputedStyle(node);
                if (nativeCanvas && (s.opacity !== '1' || s.mixBlendMode !== 'normal' ||
                    s.outlineStyle !== 'none' || s.translate !== 'none' || s.rotate !== 'none' ||
                    s.scale !== 'none' || s.backdropFilter !== 'none' || s.visibility !== 'visible' ||
                    s.backgroundColor !== 'rgba(0, 0, 0, 0)' || s.overflow === 'scroll')) return 0;
                if (s.filter !== 'none' || s.transform !== 'none' || s.backgroundImage !== 'none' ||
                    s.boxShadow !== 'none' || s.clipPath !== 'none' || s.maskImage !== 'none' ||
                    s.borderWidth !== '0px' || s.padding !== '0px' || s.borderRadius !== '0px' ||
                    s.imageRendering !== 'auto' || getComputedStyle(node,'::before').content !== 'none' ||
                    getComputedStyle(node,'::after').content !== 'none') return 0;
            }
            return Math.max(canvas.width, Math.ceil(canvas.height * innerWidth / innerHeight));
            """, arguments: ["t": max(time, 0), "preview": preview, "nativeCanvas": canUseCanvas, "checkBand": bandEligible], contentWorld: .page)
            let requestedWidth = CGFloat((value as? NSNumber)?.doubleValue ?? 0)
            pictures = (value as? [[NSNumber]] ?? []).prefix(8).compactMap { rect in
                guard rect.count == 4, rect.allSatisfy({ (0...1).contains($0.doubleValue) }) else { return nil }
                let area = CGRect(x: rect[0].doubleValue, y: rect[1].doubleValue,
                                  width: rect[2].doubleValue, height: rect[3].doubleValue)
                let clipped = area.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                return clipped.isEmpty ? nil : clipped
            }
            nativeWidth = preview || (canUseCanvas && requestedWidth == viewport.width) ? requestedWidth : 0
            if bandEligible, let bounds = value as? [NSNumber] {
                if bounds.isEmpty { return HTMLMotionCapture(bitmap: nil) }
                if bounds.count == 2 {
                    let band = CGRect(x: 0, y: bounds[0].doubleValue, width: viewport.width,
                                      height: bounds[1].doubleValue - bounds[0].doubleValue)
                    region = HTMLMotionLayout.alignedRegion(band, viewport: page.viewport, output: pixelSize) ?? viewport
                }
            } else if bandEligible, pixelSize.width * pixelSize.height <= 16 * 1_024 * 1_024,
                      let current = HTMLMotionLayout(value, modified: page.modified),
                      !current.hasVectors || pixelSize.width >= 2 * viewport.width {
                layout = current
                if let reference, reference.image.extent.size == pixelSize,
                   let dirty = current.changes(from: reference.layout, viewport: page.viewport) {
                    if dirty.isEmpty { return HTMLMotionCapture(bitmap: nil, reference: reference) }
                    if let partial = HTMLMotionLayout.alignedRegion(dirty, viewport: page.viewport, output: pixelSize) {
                        region = partial
                        base = reference
                    }
                }
            }
        } catch { return nil }
        let config = WKSnapshotConfiguration()
        config.rect = region
        // snapshotWidth is in points; WebKit renders at the screen's scale,
        // so ask for exactly the pixels needed (vector text stays sharp).
        let backing = page.window.backingScaleFactor
        // Upscaling a 1920px canvas to a 3K/5K NSImage would add a large
        // per-frame WebKit readback with no extra source detail. Keep its
        // original pixels; the existing CI transform maps them into the
        // exact requested rectangle. Mixed and vector pages stay at output resolution.
        let width = nativeWidth >= 2 ? min(nativeWidth, pixelSize.width) : pixelSize.width
        config.snapshotWidth = NSNumber(value: Double(max(width, 2) / max(backing, 1)))
        config.afterScreenUpdates = true
        if pictures.isEmpty {
            page.lastPicturePaint = -.infinity
        } else if CACurrentMediaTime() - page.lastPicturePaint > 0.3 {
            // Prime only the first paint after a reveal or inactivity. A
            // translucent reflection can hide a missing photograph from a
            // flat-colour check. Never display this small intermediate image.
            let warm = WKSnapshotConfiguration()
            warm.rect = viewport
            warm.snapshotWidth = NSNumber(value: Double(min(width, 256) / max(backing, 1)))
            warm.afterScreenUpdates = true
            _ = try? await page.web.takeSnapshot(configuration: warm)
        }
        if region != viewport {
            let scale = pixelSize.width / viewport.width
            let pixels = region.applying(CGAffineTransform(scaleX: scale, y: scale))
            config.snapshotWidth = NSNumber(value: Double(pixels.width.rounded() / max(backing, 1)))
            if let bitmap = await readPixels(page, config), bitmap.width == Int(pixels.width.rounded()),
               bitmap.height == Int(pixels.height.rounded()) {
                return HTMLMotionCapture(bitmap: bitmap, originY: Int((pixelSize.height - pixels.maxY).rounded()),
                                         originX: Int(pixels.minX.rounded()), layout: layout, reference: base)
            }
            // A scale change while painting must not shift the replacement.
            config.rect = viewport
            config.snapshotWidth = NSNumber(value: Double(width / max(backing, 1)))
        }
        if !preview && width < pixelSize.width {
            if let bitmap = await readPixels(page, config),
               bitmap.width == Int(viewport.width), bitmap.height == Int(viewport.height) {
                return HTMLMotionCapture(bitmap: bitmap)
            }
            // Backing scale changed or WebKit rounded one axis. Retry at full resolution.
            guard !Task.isCancelled else { return nil }
            config.snapshotWidth = NSNumber(value: Double(pixelSize.width / max(page.window.backingScaleFactor, 1)))
        }
        guard let bitmap = await readPixels(page, config, pictures: pictures) else { return nil }
        if !pictures.isEmpty { page.lastPicturePaint = CACurrentMediaTime() }
        return HTMLMotionCapture(bitmap: bitmap, layout: layout)
    }

    private func readPixels(_ page: Page, _ config: WKSnapshotConfiguration, pictures: [CGRect] = []) async -> CGImage? {
        // WebKit can report a decoded image but paint just its backdrop on
        // the first snapshot. Retry only a suspicious paint, at the same
        // time, without another seek or DOM change. Solid artwork is valid.
        var first: CGImage?
        for _ in 0..<2 {
            guard !Task.isCancelled else { return nil }
            guard let image = try? await page.web.takeSnapshot(configuration: config) else { return first }
            let pixels = HTMLMotionSnapshotPixels(image: image)
            let (bitmap, flat) = await Task.detached(priority: .userInitiated) {
                let bitmap = pixels.image()
                return (bitmap, bitmap.map { HTMLMotionSnapshotPixels.isFlat($0, in: pictures) } ?? false)
            }.value
            guard !Task.isCancelled else { return nil }
            guard let bitmap else { return first }
            if !flat || first != nil || page.confirmedSolidPicture {
                page.confirmedSolidPicture = flat
                return bitmap
            }
            first = bitmap
        }
        return first
    }

    nonisolated static func fitted(_ bitmap: CGImage, to pixelSize: CGSize) -> CIImage? {
        fitted(CIImage(cgImage: bitmap), to: pixelSize)
    }

    nonisolated static func fitted(_ ci: CIImage, to pixelSize: CGSize) -> CIImage? {
        // WebKit rounds the viewport and snapshot to whole pixels independently.
        // Map that raster to the requested rectangle, including its last row.
        let target = CGRect(origin: .zero, size: pixelSize)
        guard ci.extent != target else { return ci }
        guard ci.extent.width > 0, ci.extent.height > 0 else { return nil }
        return ci.clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -ci.extent.minX, y: -ci.extent.minY))
            .transformed(by: CGAffineTransform(scaleX: target.width / ci.extent.width, y: target.height / ci.extent.height))
            .cropped(to: target)
    }


    private func prepare(_ page: Page, path: String, properties: [String: AnimationPropertyValue],
                         edits: [String: MotionElementEdit]) async {
        var merged: [String: AnimationPropertyValue] = [:]
        for (name, value) in page.documentParams ?? HTMLMotion.declaredParams(path: path) {
            merged[name] = switch value {
            case let .string(s): s.hasPrefix("#") ? HexColor(s).map { .color($0) } ?? .string(s) : .string(s)
            case let .number(n): .number(n)
            case let .boolean(b): .boolean(b)
            }
        }
        merged.merge(properties) { _, user in user }
        await prepare(page, merged: merged, edits: edits)
    }

    /// Writes fields, then element edits, only when they changed.
    private func prepare(_ page: Page, merged: [String: AnimationPropertyValue], edits: [String: MotionElementEdit]) async {
        if !page.splitApplied || page.appliedPropertiesValue != merged {
            let props = Self.propertiesScript(merged)
            page.splitApplied = true
            page.appliedPropertiesValue = merged
            if props != page.appliedProperties {
                page.appliedProperties = props
                page.appliedEdits = nil
                page.appliedEditsValue = nil
                _ = try? await page.web.callAsyncJavaScript(props, contentWorld: .page)
            }
        }
        if page.appliedEditsValue != edits {
            page.appliedEditsValue = edits
            let editsScript = Self.editsScript(edits)
            if editsScript != page.appliedEdits {
                page.appliedEdits = editsScript
                page.confirmedSolidPicture = false
                _ = try? await page.web.callAsyncJavaScript(editsScript, contentWorld: .page)
            }
        }
    }

    /// Seeking through an entire scene must never touch a preview or export page.
    func review(path: String, viewport: CGSize, properties: [String: AnimationPropertyValue],
                edits: [String: MotionElementEdit], script: String, arguments: [String: Double]) async -> [String: Any]? {
        guard reviewOnly, let page = await page(for: path, viewport: viewport) else { return nil }
        await acquire(page)
        defer { release(page) }
        guard !Task.isCancelled, !page.retired else { return nil }
        configureViewport(page, size: viewport)
        await prepare(page, path: path, properties: properties, edits: edits)
        guard !Task.isCancelled, !page.retired else { return nil }
        return try? await page.web.callAsyncJavaScript(script, arguments: arguments, contentWorld: .page) as? [String: Any]
    }

    func elements(path: String, properties: [String: AnimationPropertyValue], time: Double, canvas: CGSize,
                  edits: [String: MotionElementEdit]) async -> [MotionElement] {
        let viewport = Self.viewport(for: canvas)
        guard let page = await page(for: path, viewport: viewport) else { return [] }
        await acquire(page)
        defer { release(page) }
        guard !Task.isCancelled, !page.retired else { return [] }
        configureViewport(page, size: viewport)
        await prepare(page, path: path, properties: properties, edits: edits)
        let raw = try? await page.web.callAsyncJavaScript(Self.elementsScript, arguments: ["t": max(time, 0)], contentWorld: .page)
        guard let list = raw as? [[String: Any]] else { return [] }
        return list.compactMap { item in
            guard let key = item["key"] as? String, let name = item["name"] as? String,
                  let x = (item["x"] as? NSNumber)?.doubleValue, let y = (item["y"] as? NSNumber)?.doubleValue,
                  let w = (item["w"] as? NSNumber)?.doubleValue, let h = (item["h"] as? NSNumber)?.doubleValue else { return nil }
            return MotionElement(id: key, name: name, text: item["text"] as? String,
                                 kind: item["kind"] as? String ?? "box",
                                 color: item["color"] as? String, fill: item["fill"] as? String,
                                 fontFamily: item["fontFamily"] as? String, fontWeight: item["fontWeight"] as? Int,
                                 frame: CGRect(x: x, y: y, width: w, height: h), viewport: viewport)
        }
    }

    /// Applies the user's element edits on top of the page's own animation:
    /// the CSS `translate` property composes with any animated `transform`.
    private static func editsScript(_ edits: [String: MotionElementEdit]) -> String {
        var object: [String: Any] = [:]
        for (key, edit) in edits where !edit.isEmpty {
            var entry: [String: Any] = ["dx": edit.dx, "dy": edit.dy, "hidden": edit.hidden, "scale": edit.scale]
            if let text = edit.text { entry["text"] = text }
            if let color = edit.color { entry["color"] = color }
            if let family = edit.fontFamily { entry["fontFamily"] = family }
            if let weight = edit.fontWeight { entry["fontWeight"] = weight }
            if let fill = edit.fill { entry["fill"] = fill }
            if let radius = edit.radius { entry["radius"] = radius }
            if let width = edit.strokeWidth { entry["strokeWidth"] = width }
            if let stroke = edit.strokeColor { entry["strokeColor"] = stroke }
            if edit.rotation != 0 { entry["rotation"] = edit.rotation }
            if edit.opacity != 1 { entry["opacity"] = edit.opacity }
            if let image = edit.image, let data = try? Data(contentsOf: ProjectFiles.url(image)) {
                // Inlined: the page is loaded from a string and has no file access.
                let type = UTType(filenameExtension: URL(fileURLWithPath: image).pathExtension)?.preferredMIMEType ?? "image/png"
                entry["image"] = "data:\(type);base64," + data.base64EncodedString()
            }
            object[key] = entry
        }
        let json = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return """
            \(elementKeyScript)
            const edits = \(json);
            const previousSources = window.__dogscElementEdits?.sources;
            window.__dogscElementEdits?.restore();
            // Remember only the declarations this revision changes. Removing
            // all inline styles on a drag can erase an authored background,
            // colour or opacity, even when only the position was edited.
            const undo = [], fades = [], labels = [];
            const setStyle = (node, name, value, priority = '') => {
              const old = node.style.getPropertyValue(name), flag = node.style.getPropertyPriority(name);
              undo.push(() => node.style.setProperty(name, old, flag));
              node.style.setProperty(name, value, priority);
            };
            window.__dogscElementEdits = {
              restore() {
                for (const revert of undo.reverse()) revert();
                window.__dogscElementEdits = null;
              }
            };
            const bgEdit = edits['background'];
            const bgEl = dogscBackground();
            if (bgEdit) {
              if (bgEdit.fill) { setStyle(bgEl, 'background-color', bgEdit.fill, 'important'); }
              if (bgEdit.image) {
                // Its own layer just above the background and below every
                // child, so full-screen gradients or canvases can't cover it.
                const layer = document.createElement('div');
                layer.setAttribute('data-dogsc-bglayer', '');
                layer.style.cssText = 'position:' + (bgEl === document.body ? 'fixed' : 'absolute') + ';inset:0;z-index:-1;pointer-events:none;background:center/cover no-repeat url("' + bgEdit.image + '")';
                if (bgEl !== document.body && getComputedStyle(bgEl).position === 'static') setStyle(bgEl, 'position', 'relative');
                setStyle(bgEl, 'isolation', 'isolate');
                undo.push(() => layer.remove());
                bgEl.append(layer); // appended: index-based element keys stay put
                for (const c of bgEl.children) {
                  if (c === layer) continue;
                  const r = c.getBoundingClientRect(), cs = getComputedStyle(c);
                  if (r.width >= innerWidth * 0.95 && r.height >= innerHeight * 0.95 && (c.tagName === 'CANVAS' || (cs.backgroundImage || 'none') !== 'none')) {
                    setStyle(c, 'visibility', 'hidden');
                  }
                }
              }
              else if (bgEdit.fill) { setStyle(bgEl, 'background-image', 'none', 'important'); }
              if (bgEdit.hidden) {
                setStyle(bgEl, 'background-color', 'transparent', 'important');
                setStyle(bgEl, 'background-image', 'none', 'important');
              }
            }
            for (const el of dogscElements()) {
              const e = edits[dogscKey(el)];
              if (!e) continue;
              if (e.dx || e.dy) setStyle(el, 'translate', e.dx + 'px ' + e.dy + 'px');
              if (e.hidden) setStyle(el, 'visibility', 'hidden');
              if (e.scale && Math.abs(e.scale - 1) > 0.0001) setStyle(el, 'scale', String(e.scale));
              if (e.color) setStyle(el, 'color', e.color, 'important');
              if (e.fontFamily || typeof e.fontWeight === 'number') {
                const textNodes = [el, ...el.querySelectorAll('*')].filter(node => node === el ||
                  [...node.childNodes].some(c => c.nodeType === 3 && c.textContent.trim()));
                for (const node of textNodes) {
                  if (e.fontFamily) setStyle(node, 'font-family', JSON.stringify(e.fontFamily) + ', sans-serif', 'important');
                  if (typeof e.fontWeight === 'number') setStyle(node, 'font-weight', String(e.fontWeight), 'important');
                }
              }
              if (typeof e.rotation === 'number') setStyle(el, 'rotate', e.rotation + 'deg');
              if (typeof e.opacity === 'number') {
                fades.push([el, e.opacity]);
                setStyle(el, 'opacity', String(e.opacity), 'important');
              }
              if (typeof e.radius === 'number') setStyle(el, 'border-radius', e.radius + 'px', 'important');
              if (typeof e.strokeWidth === 'number' || e.strokeColor) {
                const w = typeof e.strokeWidth === 'number' ? e.strokeWidth : 2, c = e.strokeColor || 'currentColor';
                if (el.tagName.toLowerCase() === 'svg') { setStyle(el, 'stroke', c, 'important'); setStyle(el, 'stroke-width', String(w), 'important'); }
                else { setStyle(el, 'outline', w > 0 ? (w + 'px solid ' + c) : 'none', 'important'); setStyle(el, 'outline-offset', (-w) + 'px', 'important'); }
              }
              if (e.fill) {
                const cs = getComputedStyle(el);
                const bgPainted = cs.backgroundColor !== 'rgba(0, 0, 0, 0)' || (cs.backgroundImage || 'none') !== 'none';
                if (el.tagName.toLowerCase() === 'svg') setStyle(el, 'fill', e.fill, 'important');
                else if (!bgPainted && parseFloat(cs.borderTopWidth) + parseFloat(cs.borderLeftWidth) > 0) setStyle(el, 'border-color', e.fill, 'important');
                else setStyle(el, 'background-color', e.fill, 'important');
              }
              if (e.image) {
                if (el.tagName === 'IMG') {
                  const src = el.getAttribute('src');
                  undo.push(() => src === null ? el.removeAttribute('src') : el.setAttribute('src', src));
                  el.setAttribute('src', e.image);
                } else setStyle(el, 'background-image', 'url("' + e.image + '")');
              }
              if (typeof e.text === 'string' && [...el.children].every(c => c.matches('.dogsc-unit'))) {
                const original = el.textContent;
                undo.push(() => { el.textContent = original; el.removeAttribute('data-split-done'); });
                el.textContent = e.text;
                labels.push([el, e.text]);
                el.removeAttribute('data-split-done');
              }
            }
            \(HTMLMotionPage.splitTextScript)
            // CSS backgrounds have no decode() of their own. Keep one image
            // per embedded URL for this revision. A drag can reuse the same
            // decoder without replacing the author's DOM or fetching a URL.
            const pictures = [], sources = new Map();
            for (const el of document.querySelectorAll('img, [style*="data:image/" i]')) {
              if (el.tagName === 'IMG') { pictures.push([el, el]); continue; }
              const url = /^url[(]"(data:image[/][^"]+)"[)]$/i.exec(el.style.backgroundImage)?.[1];
              if (!url) continue;
              let image = sources.get(url) || previousSources?.get(url);
              if (!image) {
                image = new Image();
                image.decoding = 'sync';
                image.src = url;
              }
              sources.set(url, image);
              pictures.push([el, image]);
            }
            window.__dogscElementEdits.sources = sources;
            if (pictures.length) window.__dogscElementEdits.pictureState = async () => {
              const decoding = new Set();
              const areas = [];
              for (const [el, image] of pictures) {
                const r = el.getBoundingClientRect();
                let shown = el.isConnected && r.width > 0 && r.height > 0 &&
                  r.bottom > 0 && r.right > 0 && r.top < innerHeight && r.left < innerWidth &&
                  getComputedStyle(el).visibility === 'visible';
                for (let p = el; shown && p; p = p.parentElement) shown = getComputedStyle(p).opacity !== '0';
                if (shown) {
                  if (el !== image || (image.complete && image.naturalWidth)) decoding.add(image);
                  const x = Math.max(0, r.left), y = Math.max(0, r.top);
                  const w = Math.min(innerWidth, r.right) - x, h = Math.min(innerHeight, r.bottom) - y;
                  if (w >= 64 && h >= 64 && areas.length < 8)
                    areas.push([x / innerWidth, y / innerHeight, w / innerWidth, h / innerHeight]);
                }
              }
              // Recheck after seeking. Offscreen WebKit pages can discard
              // decoded pixels while paused. Never wait for a network load.
              if (decoding.size) await Promise.allSettled(Array.from(decoding, image => image.decode()));
              return areas.length ? areas : null;
            };
            // Some pages assign textContent and style.opacity in every seek.
            // Reconcile only explicitly edited leaves, in the same seek IPC.
            if (fades.length || labels.length) window.__dogscElementEdits.finish = () => {
              for (const [el, text] of labels) {
                if (!el.childElementCount && el.textContent !== text) el.textContent = text;
              }
              for (const [el, factor] of fades) {
                // Setting style.opacity in JS replaces our inline !important.
                // Scale that frame's fade, never the previously edited result.
                if (el.style.getPropertyPriority('opacity') === 'important') continue;
                const alpha = Number(getComputedStyle(el).opacity);
                el.style.setProperty('opacity', String(alpha * factor), 'important');
              }
            };
            return 1;
            """
    }

    /// Which elements are pickable and their stable keys. An element with
    /// an id, a data-param or a data-name is one; so is any element that
    /// holds text or is a leaf drawing (svg, img, canvas) directly under the
    /// page's layout. Units of split text are never picked on their own.
    private static let elementKeyScript = """
        function dogscKey(el) {
          if (el.id) return '#' + el.id;
          if (el.dataset.param) return 'param:' + el.dataset.param;
          if (el.dataset.name) return 'name:' + el.dataset.name;
          const path = []; let n = el;
          while (n && n !== document.body) { path.unshift(Array.prototype.indexOf.call(n.parentElement.children, n)); n = n.parentElement; }
          return 'path:' + path.join('.');
        }
        // Anything that is drawn is pickable: text, pictures, shapes and
        // decoration (lines, dots, rings, bars — an empty element painted by
        // a background, border or shadow). Pure layout wrappers are not; nor
        // are split-text units on their own. A full-frame layer is the page
        // background (see dogscBackground), not an element.
        function dogscPaints(el, cs) {
          const bg = cs.backgroundColor, img = cs.backgroundImage || 'none';
          const paintedBg = (bg && bg !== 'rgba(0, 0, 0, 0)' && bg !== 'transparent') || img !== 'none';
          const border = ['Top', 'Right', 'Bottom', 'Left'].some(s => parseFloat(cs['border' + s + 'Width']) > 0
            && cs['border' + s + 'Style'] !== 'none' && cs['border' + s + 'Color'] !== 'rgba(0, 0, 0, 0)');
          return paintedBg || border || (cs.boxShadow && cs.boxShadow !== 'none');
        }
        function dogscElements() {
          const out = [];
          for (const el of document.body.querySelectorAll('*')) {
            if (el.closest('.dogsc-unit') || ['SCRIPT', 'STYLE', 'META', 'BR', 'TEMPLATE'].includes(el.tagName)) continue;
            if (el.closest('svg') && el.tagName.toLowerCase() !== 'svg') continue;
            const cs = getComputedStyle(el);
            if (cs.display === 'none') continue;
            const named = el.id || el.dataset.param || el.dataset.name;
            const ownText = [...el.childNodes].some(c => c.nodeType === 3 && c.textContent.trim()) || el.querySelector(':scope > .dogsc-unit');
            const tag = el.tagName.toLowerCase();
            const drawing = ['svg', 'img', 'canvas', 'video'].includes(tag);
            const r = el.getBoundingClientRect();
            const fullFrame = r.width >= innerWidth * 0.95 && r.height >= innerHeight * 0.95;
            if (fullFrame) continue;
            // A wrapper whose children carry the drawing is not itself a target
            // unless it paints something or is named.
            const leafish = el.children.length === 0 || ownText;
            if (!(named || ownText || drawing || (dogscPaints(el, cs) && (leafish || !el.querySelector('*'))) || (dogscPaints(el, cs) && el.children.length <= 1))) continue;
            out.push(el);
          }
          return out;
        }
        // The page background: the first full-frame layer that paints, or body.
        function dogscBackground() {
          for (const el of [document.body, ...document.body.querySelectorAll(':scope > *, :scope > * > *')]) {
            const r = el.getBoundingClientRect();
            if (r.width >= innerWidth * 0.95 && r.height >= innerHeight * 0.95) {
              const cs = getComputedStyle(el);
              if (cs.backgroundColor !== 'rgba(0, 0, 0, 0)' || (cs.backgroundImage || 'none') !== 'none') return el;
            }
          }
          return document.body;
        }
        """

    // Editing, preview and exact export must all see the same sought DOM.
    private static let seekScript = """
        const ms = t * 1000;
        if (window.dogsc && typeof window.dogsc.seek === 'function') { await window.dogsc.seek(t); }
        for (const a of document.getAnimations()) { a.pause(); a.currentTime = ms; }
        window.__dogscElementEdits?.finish?.();
        """

    private static let elementsScript = """
        \(elementKeyScript)
        \(seekScript)
        const bg = dogscBackground(), bgcs = getComputedStyle(bg);
        const bgHex = (() => { const m = (bgcs.backgroundColor || '').match(/\\d+(\\.\\d+)?/g); if (!m || m.length < 3) return null;
          return '#' + m.slice(0, 3).map(v => (+v).toString(16).padStart(2, '0')).join('').toUpperCase(); })();
        const background = { key: 'background', name: '背景', text: null, x: 0, y: 0, w: innerWidth, h: innerHeight,
          kind: 'background', color: null, fill: bgHex };
        return [background].concat(dogscElements().map(el => {
          const r = el.getBoundingClientRect();
          const cs = getComputedStyle(el);
          const tag = el.tagName.toLowerCase();
          const text = el.querySelector('.dogsc-unit') || [...el.childNodes].some(c => c.nodeType === 3 && c.textContent.trim())
            ? el.textContent.trim() : null;
          const shape = (() => {
            if (tag === 'img') return '图片';
            if (tag === 'svg') return '图形';
            const r0 = el.getBoundingClientRect();
            const radiusText = cs.borderTopLeftRadius || '0';
            const radius = radiusText.includes('%') ? parseFloat(radiusText) / 100 * Math.min(r0.width, r0.height) : parseFloat(radiusText);
            const round = radius >= Math.min(r0.width, r0.height) / 2 - 1;
            const thin = Math.min(r0.width, r0.height) <= 8;
            const ringOnly = cs.backgroundColor === 'rgba(0, 0, 0, 0)' && parseFloat(cs.borderTopWidth) > 0;
            if (thin) return '线条';
            if (round && ringOnly) return '圆环';
            if (round) return r0.width < 60 ? '圆点' : '圆形';
            if ((cs.backgroundImage || 'none').includes('url(')) return '图片';
            return '色块';
          })();
          const name = el.dataset.name || el.dataset.param || (el.id && !/^[a-z]{1,3}\\d*$/i.test(el.id) ? el.id : null)
            || (text ? text.slice(0, 18) : shape);
          const image = tag === 'img' || (cs.backgroundImage || 'none').includes('url(');
          const hex = c => { const m = (c || '').match(/\\d+(\\.\\d+)?/g); if (!m || m.length < 3 || (m.length > 3 && +m[3] === 0)) return null;
            return '#' + m.slice(0, 3).map(v => (+v).toString(16).padStart(2, '0')).join('').toUpperCase(); };
          const kind = image ? 'image' : text ? 'text' : (tag === 'svg' ? 'shape' : 'box');
          return { key: dogscKey(el), name, text, x: r.x, y: r.y, w: r.width, h: r.height, kind,
                   color: text ? hex(cs.color) : null,
                   fontFamily: text ? cs.fontFamily : null, fontWeight: text ? parseInt(cs.fontWeight) || 400 : null,
                   fill: tag === 'svg' ? hex(cs.fill) : (hex(cs.backgroundColor) ||
                     (parseFloat(cs.borderTopWidth) > 0 ? hex(cs.borderTopColor) : null) ||
                     (parseFloat(cs.borderLeftWidth) > 0 ? hex(cs.borderLeftColor) : null)) };
        }).filter(e => e.w >= 1 && e.h >= 1 && (e.w > 2 || e.h > 2)));
        """

    private func touchPage(_ path: String) {
        pageAccessOrder.removeAll { $0 == path }
        pageAccessOrder.append(path)
    }

    private func notifySpaceAvailable() {
        if !waitingForSpace.isEmpty { waitingForSpace.removeFirst().resume() }
    }

    /// Starting a WebKit content process registers installed fonts on the
    /// main thread. Transfer an idle thumbnail surface to the preview instead.
    /// Never transfer a live frame, navigation, waiter or editor state.
    private func takeIdleSurface(viewport: CGSize) -> (WKWebView, NSWindow)? {
        guard waitingForSpace.isEmpty, let key = pageAccessOrder.first(where: { key in
            guard let page = pages[key] else { return false }
            return page.loaded && !page.busy && page.reservations == 0 && !page.web.isLoading
        }), let page = pages.removeValue(forKey: key) else { return nil }
        pageAccessOrder.removeAll { $0 == key }
        page.retired = true
        page.web.navigationDelegate = nil
        if page.window.isVisible { page.window.orderOut(nil) }
        configureViewport(page, size: viewport)
        return (page.web, page.window)
    }

    private func makeSurface(viewport: CGSize) -> (WKWebView, NSWindow) {
        let config = WKWebViewConfiguration()
        if reviewOnly || verifyResources { config.websiteDataStore = .nonPersistent() }
        if verifyResources {
            config.userContentController.addUserScript(WKUserScript(source: """
                window.__dogscEmbedded = true;
                document.addEventListener('securitypolicyviolation', () => { window.__dogscEmbedded = false }, true);
                """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
        }
        config.userContentController.addUserScript(WKUserScript(source: "window.__dogscTimelineControlled = true;",
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.suppressesIncrementalRendering = true
        let web = WKWebView(frame: CGRect(origin: .zero, size: viewport), configuration: config)
        web.setValue(false, forKey: "drawsBackground")
        // Attach each web view to a window so WebKit uses the right backing
        // scale. A preview snapshot does not require an on-screen surface.
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10_000, y: -10_000), size: viewport),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.contentView = web
        // A preview is explicitly sought and captured, never displayed by
        // AppKit. Keep the Retina backing window but leave it unordered.
        if orderedWindows { window.orderBack(nil) }
        return (web, window)
    }

    private func page(for path: String, viewport: CGSize, document: PreparedMotionDocument? = nil) async -> Page? {
        let revision = generation
        let url = URL(fileURLWithPath: path)
        let modified = tracksFileModifications
            ? ((try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
            : .distantPast
        while true {
            guard generation == revision, !Task.isCancelled else {
                notifySpaceAvailable()
                return nil
            }
            if let page = pages[path] {
                if page.documentDigest == document?.source.digest,
                   !tracksFileModifications || page.modified == modified {
                    page.reservations += 1
                    touchPage(path)
                    if !page.loaded { await withCheckedContinuation { page.waiters.append($0) } }
                    return page
                }
                pages.removeValue(forKey: path)
                pageAccessOrder.removeAll { $0 == path }
                retire(page)
            }
            if pages.count < maxCachedPages { break }
            if let candidate = pageAccessOrder.first(where: {
                guard let page = pages[$0] else { return false }
                return !page.busy && page.reservations == 0
            }), let removed = pages.removeValue(forKey: candidate) {
                pageAccessOrder.removeAll { $0 == candidate }
                retire(removed)
                break
            }
            // Many thumbnails can enter together. Bound *open windows*, not
            // just the number left over after all the snapshots finish.
            await withCheckedContinuation { waitingForSpace.append($0) }
        }
        guard let raw = document?.html ?? (try? String(contentsOf: url, encoding: .utf8)) else {
            notifySpaceAvailable()
            return nil
        }
        // Prepared documents already fingerprint the corrected page.
        let html = document == nil ? TitleSceneAssets.correctedPortraitPage(raw, at: url) ?? raw : raw
        let (web, window) = idleSurfaceSource?.takeIdleSurface(viewport: viewport)
            ?? makeSurface(viewport: viewport)
        web.navigationDelegate = self
        let page = Page(web: web, window: window, viewport: viewport, modified: modified)
        page.documentDigest = document?.source.digest
        page.documentParams = document?.params
        page.reservations = 1
        pages[path] = page
        touchPage(path)
        if reviewOnly || verifyResources {
            // Both reviews and speculative preparation must be self-contained.
            let document = Self.isolatedHTML(html)
            // With a file base WebKit can silently discard a missing relative
            // image before applying CSP. Resolve it against an inert origin so
            // the policy above rejects and reports it, even in CSS.
            web.loadHTMLString(document, baseURL: verifyResources ? URL(string: "https://motion.invalid/") : nil)
        } else {
            web.loadHTMLString(html, baseURL: url.deletingLastPathComponent())
        }
        // Never wait forever: a page that fails or stalls renders nothing.
        Task { @MainActor [weak self, weak page] in
            try? await Task.sleep(for: .seconds(8))
            guard let page, !page.retired, !page.loaded else { return }
            self?.navigationFailed(page.web)
        }
        await withCheckedContinuation { page.waiters.append($0) }
        return page.loaded ? page : nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        // The resource policy does not cover page-level redirects.
        if reviewOnly && action.request.url?.absoluteString != "about:blank" { return .cancel }
        if verifyResources {
            guard let page = pages.values.first(where: { $0.web === webView }) else { return .cancel }
            guard !page.startedDocument, action.targetFrame?.isMainFrame == true else {
                page.blockedNavigation = true
                return .cancel
            }
            page.startedDocument = true
        }
        return .allow
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            // Fonts must be ready before the first frame is taken.
            _ = try? await webView.callAsyncJavaScript("await document.fonts.ready; return 1;", contentWorld: .page)
            self.markLoaded(webView)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.navigationFailed(webView) }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.navigationFailed(webView) }
    }

    private func navigationFailed(_ webView: WKWebView) {
        // A failed replacement navigation must never snapshot the previous
        // document. Non-preview sessions keep their existing timeout policy.
        guard idleSurfaceSource != nil || reviewOnly || verifyResources else { markLoaded(webView); return }
        guard let (path, page) = pages.first(where: { $0.value.web === webView }), !page.loaded else { return }
        pages.removeValue(forKey: path)
        pageAccessOrder.removeAll { $0 == path }
        retire(page)
        notifySpaceAvailable()
    }

    private func markLoaded(_ webView: WKWebView) {
        guard let page = pages.values.first(where: { $0.web === webView }), !page.waiters.isEmpty || !page.loaded else { return }
        page.loaded = true
        let waiting = page.waiters
        page.waiters = []
        waiting.forEach { $0.resume() }
    }

    /// Writes each param as a CSS variable and into `[data-param]` elements.
    private static func propertiesScript(_ properties: [String: AnimationPropertyValue]) -> String {
        var pairs: [String: String] = [:]
        for (key, value) in properties {
            pairs[key] = switch value {
            case let .string(s): s
            case let .number(n): n == n.rounded() ? String(Int(n)) : String(n)
            case let .boolean(b): b ? "1" : "0"
            case let .color(hex): "#" + hex.hexString.replacingOccurrences(of: "#", with: "")
            }
        }
        let json = (try? JSONSerialization.data(withJSONObject: pairs, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return "window.__dogscElementEdits?.restore();\nconst p = \(json);\n" + HTMLMotionPage.applyPropertiesScript
    }


}

/// A field a motion file declares (DogSC HTML Motion `dogsc-params`).
enum MotionParam: Equatable, Sendable {
    case string(String)
    case number(Double)
    case boolean(Bool)
}

/// No view or window is used here. Each instance exclusively owns one returned
/// snapshot and is read by one worker only, as required for NSImage threading.
private final class HTMLMotionSnapshotPixels: @unchecked Sendable {
    private let snapshot: NSImage

    init(image: NSImage) { snapshot = image }

    /// Probe a few interior pixels of visible image boxes, ignoring edges,
    /// padding and byte order. Sampling runs off the main actor.
    static func isFlat(_ bitmap: CGImage, in pictures: [CGRect]) -> Bool {
        guard !pictures.isEmpty, bitmap.bitsPerPixel == 32, bitmap.width > 0, bitmap.height > 0,
              bitmap.bytesPerRow >= bitmap.width * 4, let data = bitmap.dataProvider?.data,
              CFDataGetLength(data) >= bitmap.bytesPerRow * bitmap.height,
              let start = CFDataGetBytePtr(data) else { return false }
        return withExtendedLifetime(data) {
            let bytes = UnsafeRawPointer(start)
            return pictures.contains { rect in
                let x0 = rect.minX * Double(bitmap.width), y0 = rect.minY * Double(bitmap.height)
                let dx = rect.width * Double(bitmap.width) / 8, dy = rect.height * Double(bitmap.height) / 8
                var first: UInt32?
                for row in 2...6 {
                    let y = min(bitmap.height - 1, Int(y0 + dy * Double(row)))
                    for column in 2...6 {
                        let x = min(bitmap.width - 1, Int(x0 + dx * Double(column)))
                        let color = bytes.loadUnaligned(fromByteOffset: y * bitmap.bytesPerRow + x * 4, as: UInt32.self)
                        if let first, color != first { return false }
                        first = color
                    }
                }
                return true
            }
        }
    }

    func image() -> CGImage? {
        autoreleasepool {
            // A bitmap representation already has a CGImage. Avoid asking
            // NSImage to redraw it into an ambient window/HDR context.
            let representations = snapshot.representations
            if representations.count == 1,
               let bitmap = representations.first as? NSBitmapImageRep,
               let image = bitmap.cgImage {
                return image
            }
            guard let image = snapshot.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
            return image
        }
    }
}

/// Every caller renders and inspects motion graphics through here.
enum AnimationFrames {
    struct DeclaredProperty: Identifiable, Equatable {
        enum Kind { case string, number, boolean, color }
        let name: String
        let kind: Kind
        /// The file's own value, shown until the user changes it.
        var defaultValue: AnimationPropertyValue? = nil
        var id: String { name }
    }

    /// Resolves a clip path against the project package for relative paths.
    static func fileURL(for sourcePath: String, projectURL: URL?) -> URL {
        if sourcePath.hasPrefix("/") { return URL(fileURLWithPath: sourcePath) }
        if let projectURL { return projectURL.appendingPathComponent(sourcePath) }
        return ProjectFiles.url(sourcePath)
    }

    /// One frame on the project frame grid. Files of retired formats (Rive,
    /// DogSC Motion JSON) draw nothing.
    @MainActor
    static func image(for scene: FrameAnimationScene, frameRate: Int, pixelSize: CGSize, projectURL: URL?) async -> CIImage? {
        guard HTMLMotion.isHTMLMotion(scene.sourcePath) else { return nil }
        let fps = Double(max(frameRate, 1))
        let time = (scene.localTime * fps + 1e-6).rounded(.down) / fps
        let path = fileURL(for: scene.sourcePath, projectURL: projectURL).path
        return await HTMLMotion.image(path: path, properties: scene.properties, time: time, pixelSize: pixelSize,
                                      edits: scene.elementEdits)
    }

    @MainActor
    static func declaredProperties(sourcePath: String) async -> [DeclaredProperty] {
        guard HTMLMotion.isHTMLMotion(sourcePath) else { return [] }
        return HTMLMotion.declaredParams(path: ProjectFiles.resolve(sourcePath)).map { name, value in
            switch value {
            case let .string(s):
                if s.hasPrefix("#"), let hex = HexColor(s) {
                    .init(name: name, kind: .color, defaultValue: .color(hex))
                } else {
                    .init(name: name, kind: .string, defaultValue: .string(s))
                }
            case let .number(n): .init(name: name, kind: .number, defaultValue: .number(n))
            case let .boolean(b): .init(name: name, kind: .boolean, defaultValue: .boolean(b))
            }
        }
    }
}
