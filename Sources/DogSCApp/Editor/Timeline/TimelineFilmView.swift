import AppKit
import RecorderCore
import SwiftUI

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
        let header = frame.minY + 6
        let durationWidth = length.map { labels.width($0, panel.length, panel.white) + 12 }
        if !waveformOnly, frame.maxX - start >= max(116, (durationWidth ?? 0) + 60), let (title, tint) = name {
            let w = min(frame.maxX - start - (durationWidth ?? 0) - 17,
                        labels.width(title, panel.font, panel.white) + (tint == nil ? 31 : 43))
            rect(CGRect(x: start + 6, y: header, width: w, height: 19), panel.badge, 5, tag: true)
            let kind: TimelineGlyph.Kind = segment.media?.motionPath != nil ? .spark :
                (segment.media?.imagePath != nil ? .picture : .video)
            glyph(kind, x: start + 12, mid: header + 9.5, size: 12, color: panel.white)
            if let tint {
                rect(CGRect(x: start + 29, y: header + 6, width: 7, height: 7),
                     NSColor(tint).cgColor, 2.5, tag: true)
            }
            let indent: CGFloat = tint == nil ? 23 : 35
            if w - indent >= 16 {
                text(title, x: start + 6 + indent, mid: header + 10, width: w - indent - 4,
                     font: panel.font, color: panel.white)
            }
        }
        if frame.maxX <= bounds.width + 70, let title = length, let w = durationWidth {
            let left = frame.maxX - w - 6
            rect(CGRect(x: left, y: header, width: w, height: 19),
                 waveformOnly ? panel.raised : panel.badge, 5, tag: true)
            text(title, x: left + 5, mid: header + 10, width: w - 8, font: panel.length,
                 color: waveformOnly ? panel.secondary : panel.white)
        }
    }

    func drawFilm(segment: ResolvedRecordingSegment, input: EditorMediaInput?, session: EditorMediaSession,
                  frame: CGRect, leading: Bool, trailing: Bool, roundedBottom: Bool,
                  missing: ((Sample) -> Void)? = nil) {
        guard frame.maxX > 0, frame.minX < bounds.width, frame.height > 0 else { return }
        let viewport = max(0, -frame.minX)...min(frame.width, bounds.width - frame.minX)
        let samples: TimelineScalePictures
        func draw(origin: CGFloat, width: CGFloat, time: Int64, tolerance: Int64 = 0, coverage: Int64 = 0) {
            let picture = samples.nearest(time, in: segment)
            if let missing, picture == nil || (segment.media?.stillRole == nil && abs((picture?.key ?? time) - time) > coverage) {
                missing(.init(segment: segment, input: input, time: time, tolerance: tolerance))
            }
            guard let image = picture?.value else { return }
            let tile = pictures.next()
            let start = round((frame.minX + origin) * 2) / 2
            let end = round((frame.minX + origin + width) * 2) / 2
            tile.frame = CGRect(x: start, y: frame.minY, width: max(0.5, end - start), height: frame.height)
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
            tile.cornerRadius = mask.isEmpty ? 0 : min(8, frame.width / 2)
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
