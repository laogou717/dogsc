import CryptoKit
import Foundation
import RecorderCore

/// A verified WebKit page can be sought independently. Only a bare full-canvas
/// insert may also be relocated. Its raster is over black; subtitles are
/// composited last by the monitor using the current edit, never baked twice.
struct TimelineMotionMap {
    struct Placement {
        let output: Range<Int>
        let first: Int
        let digest: String
        let versions: Set<EditorMediaFileVersion>
        let canRelocate: Bool

        var offset: Int { output.lowerBound - first }
        func local(_ frame: Int) -> Int { frame - offset }
    }

    private struct Identity: Encodable {
        let format = "monitor-page-1"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let namespace: PreparedVideoOwner?
        // A cut keeps its origin when moved, trimmed or split. A second
        // insertion of the same file has its own clearable coverage.
        let origin: UUID?
        let html: Data
        let clock: EditorMediaFileVersion
        let dimensions: CGSize
        let fps: Int
        let aspect: Double?
        let properties: [String: AnimationPropertyValue]
        let edits: [String: MotionElementEdit]
        let images: [EditorMediaFileVersion]
    }

    private static let fps = TimelinePreviewRange.fps
    let placements: [Placement]
    private let project: RecorderProject
    private let size: CompositionSize
    private let duration: Double
    private let zooms: ZoomAnimationTrack
    private let screenMotion: ScreenMotionTrack
    private let cameraMotion: CameraMotionTrack
    private let stickers: StickerTransitionTrack

    init(request: EditorExportRequest, dimensions: CGSize, namespace: PreparedVideoNamespace,
         ranges: [Range<Int>]?) throws {
        let project = request.project
        self.project = project
        size = CompositionSize(width: dimensions.width, height: dimensions.height)
        duration = request.mediaPlan.outputDuration
        zooms = ZoomAnimationTrack(project.zoomAnimations, outputDuration: duration)
        screenMotion = ScreenMotionTrack(project.timeline.screenMotionClips)
        cameraMotion = CameraMotionTrack(project.timeline.cameraMotionClips)
        stickers = StickerTransitionTrack(project.timeline.stickerClips)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let rate = Double(Self.fps)
        var pages: [String: (EditorMediaFileVersion, Data)] = [:]
        var result = [Placement]()
        for cut in request.mediaPlan.timelineMap.segments {
            try Task.checkCancellation()
            guard let media = cut.media, let path = media.motionPath,
                  HTMLMotion.isHTMLMotion(path), media.cameraSlot == nil,
                  media.imagePath == nil, cut.playbackRate == 1 else { continue }
            let start = Int(ceil(cut.outputStart * rate - 1e-7))
            let end = Int(ceil(cut.outputEnd * rate - 1e-7))
            guard start < end, ranges?.contains(where: { $0.overlaps(start..<end) }) != false else { continue }
            let local = (cut.sourceStart + max(Double(start) / rate - cut.outputStart, 0)) * rate
            guard local.isFinite, (0..<(86_400 * rate)).contains(local) else { continue }
            let page: (EditorMediaFileVersion, Data)
            if let existing = pages[path] {
                page = existing
            } else {
                let url = ProjectFiles.url(path)
                let version = EditorMediaFileVersion(url: url)
                guard let data = try? Data(contentsOf: url), let html = String(data: data, encoding: .utf8),
                      version == EditorMediaFileVersion(url: url), Self.supportsSeeking(html) else { continue }
                page = (version, Data(SHA256.hash(data: data)))
                pages[path] = page
            }
            let clock = EditorMediaFileVersion(url: ProjectFiles.url(media.path))
            let images = media.elementEdits.values.compactMap(\.image).sorted().map {
                EditorMediaFileVersion(url: ProjectFiles.url($0))
            }
            let identity = Identity(namespace: namespace.origin ?? namespace.owner, origin: cut.insertedMarkerSourceID, html: page.1,
                clock: namespace.version(clock), dimensions: dimensions, fps: Self.fps, aspect: media.sourceAspectRatio,
                properties: media.properties, edits: media.elementEdits, images: images.map(namespace.version))
            let digest = Data(SHA256.hash(data: try encoder.encode(identity))).base64EncodedString()
            let canvas = project.screenCanvas(atOutputTime: cut.outputStart, recordingSourceID: nil)
            let plain = !media.usesFrameStyle && canvas.crop == .full && canvas.contentScale == 1
                && canvas.contentPosition == NormalizedPoint(x: 0.5, y: 0.5)
            result.append(Placement(output: start..<end, first: Int(floor(local + 1e-6)), digest: digest,
                                     versions: Set([page.0, clock] + images), canRelocate: plain))
        }
        placements = result
    }

    static func supportsSeeking(_ document: String) -> Bool {
        // The page must declare the absolute-time seek contract. Stateful
        // clocks, random simulations and external dependencies stay serial.
        // Ignore the self-contained player DogSC adds for browser playback.
        let html = HTMLMotionPage.authoredPage(document)
        let range = NSRange(location: 0, length: html.utf16.count)
        func has(_ pattern: String) -> Bool {
            (try? NSRegularExpression(pattern: pattern).firstMatch(in: html, range: range)) != nil
        }
        return has(#"\bdogsc\s*(?:\.\s*seek\s*=|=\s*\{[^}]{0,512}\bseek\b)"#)
            && !has(#"\b(?:(?:Date|performance)\s*\.\s*now|new\s+Date|Math\s*\.\s*random|setInterval|setTimeout|requestAnimationFrame)\s*\("#)
    }

    func placement(for frames: Range<Int>) -> Placement? {
        placements.first { $0.output.lowerBound <= frames.lowerBound && frames.upperBound <= $0.output.upperBound }
    }

    // Start the first snapshots while the short-lived reader and encoder
    // are being opened. The writer checks the actual viewport on every seek.
    func firstPage(at frame: Int, inputs: ExportRenderInputs) -> TimelineMotionQueue.Page? {
        let time = Double(frame) / Double(Self.fps)
        guard let media = project.timeline.insertedPlayback(atOutputTime: time)?.media,
              let size = inputs.media.insertedSources[media.path]?.displaySize, size.height > 0 else { return nil }
        let scene = self.scene(at: frame, sourceAspect: size.width / size.height)
        guard let motion = scene.insertedMotion else { return nil }
        return .init(path: ProjectFiles.resolve(motion.sourcePath), properties: motion.properties,
                     size: HTMLMotion.insertedPixelSize(scene), edits: motion.elementEdits)
    }

    private func scene(at frame: Int, sourceAspect: Double) -> FrameScene {
        FrameSceneEvaluator.renderPlan(project: project, presentationTime: Double(frame) / Double(Self.fps),
            outputDuration: duration, frameRate: Self.fps, canvasSize: size, sourceAspectRatio: sourceAspect,
            zoomTrack: zooms, screenMotionTrack: screenMotion, cameraMotionTrack: cameraMotion, stickerTrack: stickers).scene
    }

    /// Check the same resolved frames as the writer, including opening effects,
    /// lingering optics, and timed layers wholly inside a piece. No heuristic
    /// based on the first/last frame can protect a one-frame overlay.
    func isIsolated(_ frames: Range<Int>, in placement: Placement) throws -> Bool {
        guard placement.canRelocate else { return false }
        for frame in frames {
            try Task.checkCancellation()
            let scene = scene(at: frame, sourceAspect: 1)
            let screen = scene.screen
            guard let motion = scene.insertedMotion, Int(floor(motion.localTime * Double(Self.fps) + 1e-6)) == placement.local(frame),
                  scene.stickers.isEmpty, scene.animations.isEmpty, scene.videos.isEmpty,
                  scene.camera == nil, scene.keyboardHint == nil, scene.cursor == nil,
                  screen.opening == nil, screen.opacity == 1, screen.fillsFrame, screen.sourceCrop == .full,
                  screen.texture == .none, screen.exposure == nil, screen.vignette == 0,
                  screen.fieldBlur == 0, screen.focusBlur == 0, screen.zoomBlur == 0,
                  screen.motionBlur.x == 0, screen.motionBlur.y == 0 else { return false }
        }
        return true
    }
}

extension PreparedVideoKey {
    /// Include both addresses: a partial clear acts on the original stored
    /// interval, while a lease can place any slice at a new output position.
    func monitorKey(_ placement: TimelineMotionMap.Placement?, isolated: Bool) -> Self {
        let source = isolated ? placement : nil
        let monitor = PreparedVideoLayout.Monitor(digest: source?.digest ?? id, localFirst: source?.local(span.firstFrame))
        return Self.monitorKey(monitor, layout: layout, span: span, owner: owner, package: package,
                               versions: versions.union(placement?.versions ?? []))
    }

    static func monitorKey(_ monitor: PreparedVideoLayout.Monitor, layout: PreparedVideoLayout,
                           span: PreparedVideoSpan, owner: PreparedVideoOwner?,
                           package: URL?, versions: Set<EditorMediaFileVersion>) -> Self {
        var layout = layout
        layout.monitor = monitor
        let address = "monitor-1/\(monitor.digest)/\(monitor.localFirst ?? -1)/\(layout.count)"
        let hash = PreparedPicture(digest: SHA256.hash(data: Data(address.utf8)))
        return Self(id: hash.id(at: layout.first), span: span, layout: layout, package: package,
                    owner: owner, versions: versions)
    }
}

extension TimelineMotionMap {
    func restore(_ records: [String: PreparedVideoVault.MonitorRecord], vault: PreparedVideoVault,
                 directory: PreparedVideoDirectory, owner: PreparedVideoOwner, package: URL) throws -> [TimelinePreviewPiece] {
        struct Match {
            let key: PreparedVideoKey
            let offset: Int
            let ranges: [Range<Int>]
        }
        var matchesByFrame: [Int: [Match]] = [:]
        let groups = Dictionary(grouping: records, by: { $0.value.layout.monitor?.digest })
        for placement in placements where placement.canRelocate {
            guard let matches = groups[placement.digest] else { continue }
            for (id, record) in matches {
                try Task.checkCancellation()
                guard let monitor = record.layout.monitor, let local = monitor.localFirst else { continue }
                let start = local + placement.offset
                let visible = (start..<(start + record.layout.count)).clamped(to: placement.output)
                guard !visible.isEmpty else { continue }
                let shift = start - record.layout.first
                let ranges = record.ranges.compactMap { range -> Range<Int>? in
                    let mapped = ((range.lowerBound + shift)..<(range.upperBound + shift)).clamped(to: visible)
                    return mapped.isEmpty ? nil : mapped
                }
                guard !ranges.isEmpty else { continue }
                let span = try PreparedVideoSpan.covering(first: visible.lowerBound, count: visible.count,
                                                         end: duration, rate: TimelinePreviewRange.rate)
                let key = PreparedVideoKey.monitorKey(monitor, layout: record.layout, span: span, owner: owner,
                                                     package: package, versions: placement.versions)
                guard key.id == id, key.isCurrent, try isIsolated(visible, in: placement) else { continue }
                matchesByFrame[span.firstFrame, default: []].append(
                    Match(key: key, offset: visible.lowerBound - start, ranges: ranges))
            }
        }
        // Each vault lookup reads and updates the shared disk index. Lease
        // all distinct presentation addresses together. A partial clear can
        // leave more than one valid section starting at the same frame.
        var pieces: [TimelinePreviewPiece] = []
        for index in 0..<(matchesByFrame.values.map(\.count).max() ?? 0) {
            let batch = matchesByFrame.values.compactMap { $0.indices.contains(index) ? $0[index] : nil }
            let files = try vault.matches(batch.map(\.key), directory: directory)
            for match in batch {
                let span = match.key.span
                guard let source = files[span.firstFrame], !source.embedded else { continue }
                let file = PreparedVideoFile(section: span, in: source, storedFirstFrame: match.offset)
                pieces.append(.init(key: match.key, file: file, ranges: match.ranges))
            }
        }
        return pieces
    }
}
