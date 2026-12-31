import CoreImage
import RecorderCore
import SwiftUI

/// Render the same editable clips as the programme. No listener, audio player
/// or reference to the current project is installed for shelf previews.
@MainActor
final class TitleTemplatePreview {
    private let root: URL
    private let project: RecorderProject
    private let duration: Double
    private let hasPrimary: Bool
    private let renderer = HTMLMotionRenderer(tracksFileModifications: false, maxCachedPages: 4,
                                                orderedWindows: false, verifyResources: true)
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private let photos: [String: CIImage]
    private var closed = false

    init(_ document: TitleTemplate) async throws {
        let location = FileManager.default.temporaryDirectory.appendingPathComponent(
            "DogSC-TitlePreview-" + UUID().uuidString, isDirectory: true)
        var completed = false
        defer { if !completed { try? FileManager.default.removeItem(at: location) } }
        let assets = try await Task.detached(priority: .utility) {
            let assets = try TitleTemplateAssets(document)
            try FileManager.default.createDirectory(at: location, withIntermediateDirectories: false)
            try assets.publish(in: location)
            return assets
        }.value
        try Task.checkCancellation()
        var p = RecorderProject(media: .init(screen: .init(relativePath: "")))
        p.openingSequence.isEnabled = false
        p.timeline.sourceSequence = .edited([.init(sourceStart: 0, sourceDuration: document.duration)])
        p.timeline.stickerClips = assets.stickers
        p.timeline.animationClips = assets.parts.map { motion in
            var c = motion.clip
            if motion.primary {
                c.layerIndex = -10001
                let pose = motion.previewPose
                c.width = pose.width
                c.position = .init(x: pose.x, y: pose.y)
                c.opacity = 1
            }
            c.sourcePath = location.appendingPathComponent(c.sourcePath).path
            for (id, edit) in c.elementEdits {
                if let path = edit.image { c.elementEdits[id]?.image = location.appendingPathComponent(path).path }
            }
            return c
        }
        var images = [String: CIImage]()
        for s in assets.stickers where images[s.relativePath] == nil {
            guard let bytes = assets.files[s.relativePath], let image = CIImage(data: bytes) else { throw TitleIssue.image }
            images[s.relativePath] = image
        }
        photos = images
        duration = document.duration
        hasPrimary = document.primary != nil
        root = location
        project = p
        completed = true
    }

    func close() {
        guard !closed else { return }
        closed = true
        renderer.close()
        try? FileManager.default.removeItem(at: root)
    }

    func frame(_ seconds: Double, size: CGSize = .init(width: 448, height: 252)) async throws -> CGImage {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        let rect = CGRect(origin: .zero, size: size)
        let t = min(max(0, seconds), duration.nextDown)
        let scene = FrameSceneEvaluator.scene(project: project, time: t, outputDuration: duration,
            canvasSize: .init(width: size.width, height: size.height), sourceAspectRatio: size.width / size.height)
        var stack = [(Int, Int, String, CIImage)]()
        for sticker in scene.stickers {
            if let source = photos[sticker.relativePath],
               let layer = SharedFrameOverlayRenderer.stickerLayer(source: source, scene: sticker, canvasRect: rect) {
                stack.append((sticker.layerIndex, 0, sticker.id.uuidString, layer))
            }
        }
        for motion in scene.animations {
            try Task.checkCancellation()
            guard let image = await renderer.frame(path: motion.sourcePath, properties: motion.properties,
                time: motion.localTime, pixelSize: size, edits: motion.elementEdits) else { throw TitleIssue.invalidTemplate }
            let placed = SharedFrameRenderer.placedAnimation(image, animation: motion, canvasRect: rect)
            stack.append((motion.layerIndex, 1, motion.id.uuidString, SharedFrameRenderer.applyingOpacity(placed, motion.opacity)))
        }
        // Primary pages replace a black timing movie. Only an overlay
        // is transparent to the recording beneath it.
        var image = CIImage(color: hasPrimary ? .black : .clear).cropped(to: rect)
        for part in stack.sorted(by: { ($0.0, $0.1, $0.2) < ($1.0, $1.1, $1.2) }) {
            image = part.3.composited(over: image).cropped(to: rect)
        }
        guard let cg = Self.context.createCGImage(image, from: rect) else { throw TitleIssue.invalidTemplate }
        return cg
    }
}

@MainActor enum TitleTemplatePosters {
    static let images: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()
    private static var rendering = Set<String>()

    static func poster(_ entry: TitleTemplateLibrary.Entry, in library: TitleTemplateLibrary) async throws -> NSImage {
        let key = entry.digest as NSString
        while rendering.count >= 2 || rendering.contains(entry.digest) {
            if let image = images.object(forKey: key) { return image }
            try await Task.sleep(for: .milliseconds(45))
        }
        if let image = images.object(forKey: key) { return image }
        rendering.insert(entry.digest)
        defer { rendering.remove(entry.digest) }
        let document = try await library.load(entry)
        let preview = try await TitleTemplatePreview(document)
        defer { preview.close() }
        let frame = try await preview.frame(document.poster)
        try Task.checkCancellation()
        let image = NSImage(cgImage: frame, size: .zero)
        images.setObject(image, forKey: key, cost: frame.height * frame.bytesPerRow)
        return image
    }
}

struct TitleTemplateBackdrop: View {
    var body: some View {
        Canvas { context, size in
            let unit = max(6, min(16, size.width / 28))
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 0.175)))
            for (i, y) in stride(from: CGFloat(0), to: size.height, by: unit).enumerated() {
                for x in stride(from: i % 2 == 0 ? 0 : unit, to: size.width, by: unit * 2) {
                    context.fill(Path(CGRect(x: x, y: y, width: unit, height: unit)), with: .color(.white.opacity(0.045)))
                }
            }
        }.allowsHitTesting(false)
    }
}

struct TitleTemplateThumbnail: View {
    let library: TitleTemplateLibrary
    let entry: TitleTemplateLibrary.Entry
    var playing = false
    @State private var poster: NSImage?
    @State private var frame: NSImage?
    @State private var failed = false
    @Environment(\.libraryPageActive) private var active

    var body: some View {
        ZStack {
            TitleTemplateBackdrop()
            if let image = frame ?? poster ?? TitleTemplatePosters.images.object(forKey: entry.digest as NSString) {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
            } else {
                AppLineIcon(kind: failed ? .warning : .text, size: 16).foregroundStyle(.white.opacity(0.65))
            }
        }
        .task(id: active ? entry.digest : "") {
            guard active else { return }
            failed = false
            do { poster = try await TitleTemplatePosters.poster(entry, in: library) }
            catch is CancellationError {} catch { if !Task.isCancelled { failed = true } }
        }
        .task(id: active && playing ? entry.digest : "") {
            frame = nil
            guard active, playing else { return }
            do {
                try await Task.sleep(for: .milliseconds(125))
                let draft = try await library.load(entry)
                let preview = try await TitleTemplatePreview(draft)
                defer { preview.close() }
                let start = CACurrentMediaTime()
                while !Task.isCancelled {
                    let now = CACurrentMediaTime()
                    let t = (now - start).truncatingRemainder(dividingBy: draft.duration + 0.34)
                    let cg = try await preview.frame(min(t, draft.duration.nextDown))
                    try Task.checkCancellation()
                    frame = NSImage(cgImage: cg, size: .zero)
                    let delay = max(0.001, 1 / 24 - (CACurrentMediaTime() - now))
                    try await Task.sleep(for: .seconds(delay))
                }
            } catch is CancellationError {} catch { if !Task.isCancelled { failed = true } }
        }
        .allowsHitTesting(false)
    }
}
