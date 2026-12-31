import AppKit
import Observation
import RecorderCore
import SwiftUI

/// The projection is in unscaled document points. A long incoming clip can
/// continue off screen, but it must never shrink to the width of its label.
struct TimelineInsertionGap: Equatable {
    let time: Double
    let length: Double
    let splitsEffects: Bool
    let seam: CGFloat
    let advance: CGFloat
    let reserve: CGFloat

    init?(time: Double, length: Double, width: CGFloat, duration: Double, splitsEffects: Bool = false) {
        guard time.isFinite, length.isFinite, length > 0, duration.isFinite, duration > 0,
              width.isFinite, width > 0 else { return nil }
        let anchor = min(max(time, 0), duration)
        let advance = length / duration * width
        guard advance.isFinite else { return nil }
        self.time = anchor
        self.length = length
        self.splitsEffects = splitsEffects
        self.seam = anchor / duration * width
        self.advance = advance
        // At the last cut there is no trailing canvas. Reveal the leading
        // edge of the incoming media without moving the scroll position.
        self.reserve = anchor == duration ? min(advance, EditorTimelineGeometry.endAppendReserveWidth(for: width), width) : 0
    }

    var leading: CGFloat { seam - reserve }
    var trailing: CGFloat { leading + advance }

    /// Edits beginning at the cut follow the right piece. A hold covering
    /// the cut extends across ordinary media, but a recording splits it.
    func projection(start: Double, end: Double, split: Bool = false) -> (delta: CGFloat, extra: CGFloat, cut: CGFloat?) {
        if start >= time - 0.000_001 { return (advance - reserve, 0, nil) }
        guard end > time + 0.000_001 else { return (-reserve, 0, nil) }
        if split || splitsEffects {
            let x = (time - start) / length * advance
            return (-reserve, 0, x)
        }
        return (-reserve, advance, nil)
    }
}

/// Only in-process drags have trustworthy metadata before release. The
/// editor owns the live position so a move never edits or seeks the project.
@MainActor
@Observable
final class EditorRecordingDropPreview {
    struct Item {
        let name: String
        let kind: MediaAssetKind
        var duration: TimeInterval?
        var splitsEffects = false
        var isTitle = false
        var isSticker = false
        var scene: TitleScene?
        var template: TitleTemplateLibrary.Header?
        var overlayOnly: Bool { template.map { !$0.primary } ?? scene?.isOverlay ?? (isTitle || isSticker) }
        var isMovement = false
        var thumbnail: NSImage?
        var waveform: [Double] = []
        /// The bin supplies a coarse envelope for the entire file. The
        /// incoming block shows only the marked, currently visible interval.
        static func envelope(_ samples: [Double], duration: Double?,
                             marks: ClosedRange<Double>?) -> [Double] {
            guard !samples.isEmpty, let marks else { return samples }
            guard let duration, duration.isFinite, duration > 0,
                  marks.lowerBound.isFinite, marks.upperBound.isFinite else { return [] }
            let count = Double(samples.count)
            let start = Int(floor(min(max(marks.lowerBound / duration, 0), 1) * count))
            let end = Int(ceil(min(max(marks.upperBound / duration, 0), 1) * count))
            return Array(samples[start..<end])
        }

        func limited(to remaining: Double) -> Self {
            guard kind == .audio || isSticker || scene != nil else { return self }
            var copy = self
            copy.duration = min(duration ?? remaining, remaining)
            return copy
        }

        var label: String {
            duration.map { name + " · " + RecordingSourcePresentation.duration($0) } ?? name
        }
    }
    struct Location: Equatable {
        let time: Double
        let width: CGFloat
        let duration: Double
        let lane: TimelineLane?
        var x: CGFloat { time / max(duration, 0.001) * width }
    }

    private(set) var isActive = false
    private(set) var item: Item?
    private(set) var lane: TimelineLane?
    var location: Location? {
        didSet { if lane != location?.lane { lane = location?.lane } }
    }
    @ObservationIgnored private var metadata: Task<Void, Never>?
    @ObservationIgnored private var restoreVerticalPosition: (() -> Void)?

    func rememberVerticalPosition(of scroll: NSScrollView) {
        guard restoreVerticalPosition == nil else { return }
        let y = scroll.contentView.bounds.minY
        restoreVerticalPosition = { [weak scroll] in
            guard let scroll else { return }
            let clip = scroll.contentView
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
            scroll.reflectScrolledClipView(clip)
        }
    }

    func commitVerticalPosition() { restoreVerticalPosition = nil }

    var gap: TimelineInsertionGap? {
        guard let location, location.lane == nil, let item, item.kind != .audio, !item.overlayOnly, !item.isMovement,
              let length = item.duration else { return nil }
        return TimelineInsertionGap(time: location.time, length: length, width: location.width,
                                    duration: location.duration, splitsEffects: item.splitsEffects)
    }

    func end() {
        restoreVerticalPosition?()
        restoreVerticalPosition = nil
        isActive = false
        metadata?.cancel()
        metadata = nil
        location = nil
        item = nil
    }

    func begin(item value: EditorMediaDrag.Item?, project: RecorderProject,
               durations: [UUID: TimeInterval], isAudio: Bool = false, stickerLibrary: EditorStickerLibrary? = nil,
               titleLibrary: TitleTemplateLibrary? = nil) {
        end()
        isActive = true
        if isAudio { item = Item(name: appLocalized("音频"), kind: .audio) }
        guard let value else { return }
        let asset: MediaAsset
        let cache = MediaThumbnailCache.shared
        switch value {
        case let .movement(pace):
            item = Item(name: pace.libraryTitle, kind: .image, isMovement: true)
            return
        case let .score(cue, _):
            guard let sound = cue.asset else { return }
            asset = sound
        case let .sticker(key):
            let library = stickerLibrary ?? .shared
            guard let sticker = library.item(key) else { return }
            item = Item(name: sticker.title, kind: .image, duration: 3, isSticker: true,
                        thumbnail: library.thumbnail(sticker))
            return
        case let .titleTemplate(id, digest):
            guard let entry = try? (titleLibrary ?? .shared).entry(id), entry.digest == digest else { return }
            item = Item(name: entry.name, kind: .animation, duration: entry.header.duration,
                        splitsEffects: true, isTitle: entry.header.titleLane, template: entry.header)
            return
        case let .titleScene(scene):
            let spec = scene.definition
            item = Item(name: appLocalized(spec.name), kind: .animation, duration: spec.duration,
                        splitsEffects: true, isTitle: true, scene: scene, thumbnail: TitleScenePosters.cached(scene))
            return
        case let .title(card):
            item = Item(name: card.text, kind: .image, duration: 3, isTitle: true)
            return
        case let .recording(id, selection):
            guard let source = project.source(id) else { return }
            let url = RecordingSourcePresentation.url(source)
            let marks = selection ?? url.flatMap { EditorAssetMonitor.shared.sourceRange(forPath: $0.path) }
            item = Item(name: RecordingSourcePresentation.name(id, in: project), kind: .video,
                        duration: marks.map { $0.upperBound - $0.lowerBound } ?? durations[id],
                        splitsEffects: true, thumbnail: url.flatMap { cache.cachedRecordingThumbnail(for: $0) })
            if item?.duration == nil, let url {
                metadata = Task { [weak self] in
                    let length = try? await OverlayVideoSource.end(of: url)
                    guard !Task.isCancelled else { return }
                    self?.item?.duration = length
                }
            }
            return
        case let .asset(id, _):
            guard let existing = project.timeline.mediaAssets.first(where: { $0.id == id }) else { return }
            asset = existing
        case let .library(path, _):
            guard let kind = MediaAssetKind.kind(forExtension: (path as NSString).pathExtension) else { return }
            asset = MediaAsset(path: path, kind: kind)
        case let .file(url):
            guard let kind = MediaAssetKind.kind(forExtension: url.pathExtension) else { return }
            asset = MediaAsset(path: url.path, kind: kind)
        }
        let path = ProjectFiles.resolve(asset.path)
        let marks = value.sourceRange ?? EditorAssetMonitor.shared.sourceRange(forPath: path)
        let marked = marks.map { $0.upperBound - $0.lowerBound }
        let fileDuration = cache.cachedDuration(for: path)
        var seconds: Double?
        switch asset.kind {
        case .image: seconds = 3
        case .animation: seconds = marked.map { max($0, 0.1) }
        case .video, .audio: seconds = marked ?? fileDuration
        }
        item = Item(name: asset.displayName, kind: asset.kind, duration: seconds,
                    thumbnail: cache.cachedThumbnail(for: asset),
                    waveform: Item.envelope(cache.cachedWaveform(for: asset) ?? [],
                                            duration: fileDuration, marks: marks))
        if asset.kind == .audio {
            metadata = Task { [weak self] in
                let length = await cache.duration(for: path)
                guard !Task.isCancelled else { return }
                if let seconds = marked ?? length, seconds.isFinite, seconds > 0 { self?.item?.duration = seconds }
                let samples = await cache.waveform(for: asset)
                guard !Task.isCancelled else { return }
                self?.item?.waveform = Item.envelope(samples, duration: length, marks: marks)
            }
            return
        }
        guard marked == nil, asset.kind != .image else { return }
        let kind = asset.kind
        metadata = Task { [weak self] in
            let length: Double?
            switch kind {
            case .animation:
                guard HTMLMotion.isHTMLMotion(path) else { return }
                let declared = await Task.detached(priority: .utility) { HTMLMotion.declaredDuration(path: path) }.value ?? 3
                length = declared.isFinite && declared > 0 ? max(declared, 0.2) : 3
            case .video:
                length = try? await OverlayVideoSource.end(of: URL(fileURLWithPath: path))
            case .audio, .image: return
            }
            guard !Task.isCancelled, let length, length > 0, length.isFinite,
                  length != self?.item?.duration else { return }
            self?.item?.duration = length
        }
    }
}
