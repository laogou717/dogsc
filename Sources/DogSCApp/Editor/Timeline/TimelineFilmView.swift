import AppKit
import RecorderCore
import SwiftUI

/// The row, its zoom projection and the individual SwiftUI clip take
/// turns presenting the same labels. Reserve the same space on all three.
enum TimelineFilmBadge {
    static let durationThreshold: CGFloat = 58
    static let nameThreshold: CGFloat = 116
    static let trailingSpace: CGFloat = 64
    static let inset: CGFloat = 6
    static let height: CGFloat = 18
    static let padding: CGFloat = 5
    static let opacity = 0.55

    static func duration(_ seconds: TimeInterval) -> String {
        if seconds < 10 { return String(format: "%.1fs", seconds) }
        if seconds < 60 { return String(format: "%.0fs", seconds.rounded()) }
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    enum Name {
        case hidden, compact, full

        init(width: CGFloat) {
            // Keep two CJK characters plus an ellipsis before adding the media
            // glyph and the source colour. A vacant nameplate looks like a button.
            self = width < TimelineFilmBadge.nameThreshold ? .hidden : (width < 146 ? .compact : .full)
        }
    }

    static func glyph(for segment: ResolvedRecordingSegment) -> TimelineGlyph.Kind {
        if segment.media?.stillRole == .freeze { return .freezeFrame }
        if segment.media?.motionPath != nil { return .spark }
        return segment.media?.imagePath == nil ? .video : .picture
    }
}

/// Both kinds of source use the same sampling grid here and in the individual
/// filmstrip cells. Only a resting row is allowed to request missing samples.
@MainActor
class TimelineFilmView: TimelineDrawingView {
    struct Sample {
        let segment: ResolvedRecordingSegment
        let input: EditorMediaInput?
        let time: Int64
        let tolerance: Int64
    }

    private var recorded = [UUID: TimelineScalePictures]()
    private var inserted = [EditorMediaFileVersion: TimelineScalePictures]()
    private var animatedMedia = [UUID: TimelineScalePictures]()

    func discardSamples() {
        recorded.removeAll(keepingCapacity: true)
        inserted.removeAll(keepingCapacity: true)
        animatedMedia.removeAll(keepingCapacity: true)
    }

    func badges(frame: CGRect, start: CGFloat, waveformOnly: Bool, segment: ResolvedRecordingSegment,
                name: (String, Color?)?, length: String?) {
        let inset = TimelineFilmBadge.inset
        let height = TimelineFilmBadge.height
        let header = frame.minY + inset
        let padding = TimelineFilmBadge.padding
        let durationWidth = length.map { labels.width($0, panel.length, panel.white) + padding * 2 }
        let style = TimelineFilmBadge.Name(width: frame.maxX - start)
        if !waveformOnly, style != .hidden, let (title, tint) = name {
            let x = start + inset
            let showMark = style == .full && (tint != nil || segment.media?.stillRole == .freeze)
            let indent = !showMark ? inset : inset + 12 + padding + (tint == nil ? 0 : 7 + padding)
            let trailing = max(TimelineFilmBadge.trailingSpace, (durationWidth ?? 0) + inset * 2)
            let w = min(frame.maxX - x - trailing, labels.width(title, panel.font, panel.white) + indent + inset)
            rect(CGRect(x: x, y: header, width: w, height: height), panel.badge, 5, tag: true)
            if showMark {
                glyph(TimelineFilmBadge.glyph(for: segment), x: x + inset, mid: header + height / 2,
                      size: 12, color: panel.white)
                if let tint {
                    rect(CGRect(x: x + indent - padding - 7, y: header + (height - 7) / 2, width: 7, height: 7),
                         NSColor(tint).cgColor, 2.5, tag: true, stroke: panel.swatchEdge)
                }
            }
            text(title, x: x + indent, mid: header + height / 2, width: w - indent - inset,
                 font: panel.font, color: panel.white)
        }
        if frame.maxX <= bounds.width + 70, let title = length, let w = durationWidth {
            let left = frame.maxX - w - inset
            rect(CGRect(x: left, y: header, width: w, height: height),
                 waveformOnly ? panel.raised : panel.badge, 5, tag: true)
            text(title, x: left + padding, mid: header + height / 2, width: w - padding * 2, font: panel.length,
                 color: waveformOnly ? panel.secondary : panel.white)
        }
    }

    func drawFilm(segment: ResolvedRecordingSegment, input: EditorMediaInput?, session: EditorMediaSession,
                  frame: CGRect, leading: Bool, trailing: Bool, roundedBottom: Bool,
                  missing: ((Sample) -> Void)? = nil) {
        guard frame.maxX > 0, frame.minX < bounds.width, frame.height > 0 else { return }
        let viewport = max(0, -frame.minX)...min(frame.width, bounds.width - frame.minX)
        let density = drawingScale
        let samples: TimelineScalePictures
        func draw(origin: CGFloat, width: CGFloat, time: Int64, tolerance: Int64 = 0, coverage: Int64 = 0) {
            let picture = samples.nearest(time, in: segment)
            if let missing, picture == nil || (segment.media?.stillRole == nil && abs((picture?.key ?? time) - time) > coverage) {
                missing(.init(segment: segment, input: input, time: time, tolerance: tolerance))
            }
            guard let image = picture?.value else { return }
            let tile = pictures.next()
            tile.frame = EditorTimelineClipGeometry.filmTile(x: frame.minX + origin, y: frame.minY,
                                                            width: width, height: frame.height, scale: density)
            if (tile.contents as? NSObject) !== image { tile.contents = image }
            tile.contentsGravity = .resizeAspectFill
            tile.masksToBounds = true
            var mask: CACornerMask = []
            if leading && origin == 0 {
                mask.insert(.layerMinXMinYCorner)
                if roundedBottom { mask.insert(.layerMinXMaxYCorner) }
            }
            if trailing && origin + width >= frame.width - 0.01 {
                mask.insert(.layerMaxXMinYCorner)
                if roundedBottom { mask.insert(.layerMaxXMaxYCorner) }
            }
            tile.cornerRadius = mask.isEmpty ? 0 : min(EditorTimelineClipGeometry.corner, tile.frame.width / 2)
            tile.maskedCorners = mask
        }
        if let media = segment.media {
            guard let input else { return }
            let keyedByID = media.motionPath != nil
            if let cache = keyedByID ? animatedMedia[segment.id] : inserted[input.version] {
                samples = cache
            } else {
                let frames = TimelineInsertedPictures.shared.samples(version: input.version, media: media)
                samples = .init(size: nil, frames: frames)
                if keyedByID { animatedMedia[segment.id] = samples }
                else { inserted[input.version] = samples }
            }
            let plan = InsertedFilmstripLayout(size: frame.size, viewport: viewport)
            for index in plan.visible {
                let fraction = (Double(index) + 0.5) / Double(plan.count)
                draw(origin: CGFloat(index) * plan.tile, width: plan.tile,
                     time: media.stillRole == nil ? Int64((segment.sourceStart + segment.sourceDuration * fraction) * 600) : 0,
                     coverage: 30)
            }
        } else {
            let id = segment.sourceID
            if recorded[id] == nil {
                let frames = session.filmstripCachedFrames(sourceID: id, sourceStart: 0,
                                                               sourceDuration: .greatestFiniteMagnitude)
                recorded[id] = .init(size: session.sourceDisplaySize(for: id), frames: frames)
            }
            guard let cache = recorded[id] else { return }
            samples = cache
            let tiles = EditorTimelineFilmstrip.tiles(size: frame.size, sourceSize: cache.aspect,
                sourceStart: segment.sourceStart, sourceDuration: segment.sourceDuration, visibleRange: viewport)
            for tile in tiles {
                draw(origin: tile.origin, width: tile.width, time: tile.sample.timeValue,
                     tolerance: tile.sample.toleranceValue, coverage: tile.sample.coverageTicks)
            }
        }
    }
}
