import AVFoundation
import Foundation
import RecorderCore

/// The video track of a completed MP4 can itself supply editable pictures.
/// Read the sample table, never the compressed payload, to locate closed GOPs.
/// A movie with an unsupported table can still be delivered in full.
struct PreparedMovieIndex: Sendable {
    let key: PreparedMovieKey
    let sections: [String: PreparedVideoLayout]?
    /// Original pieces covered by this movie. Their bounds may be coarser
    /// than the new index. They may still be evicted under storage pressure.
    let coveredPieces: [String: PreparedVideoLayout]

    init(key: PreparedMovieKey, indexed: Bool = false, replacing original: PreparedMovieKey? = nil) {
        self.key = key
        sections = indexed ? key.pictures : nil
        coveredPieces = indexed ? (original ?? key).pictures : [:]
    }

    static func build(at url: URL, key: PreparedMovieKey, inputs: ExportRenderInputs,
                      cursors: ExportRenderInputs.Cursors) async throws -> Self {
        let rate = inputs.request.project.exportSettings.frameRate
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              let sync = try syncFrames(track, count: key.span.frameCount, rate: rate)
        else { return Self(key: key) }

        // A ten-second prepared piece normally contains several independent
        // picture groups. Reuse them on both sides of a title edit without
        // making the encoder emit more keyframes or writing extra files.
        // Bound the work on long movies and ignore tiny scene-change groups.
        let minimum = max(rate.rawValue, min(8 * rate.rawValue, key.span.frameCount / 1_024))
        var boundaries = [0]
        for frame in sync where frame - boundaries[boundaries.count - 1] >= minimum
            && key.span.frameCount - frame >= rate.rawValue {
            boundaries.append(frame)
        }
        boundaries.append(key.span.frameCount)
        let layouts = zip(boundaries, boundaries.dropFirst()).map {
            PreparedVideoLayout(first: $0, count: $1 - $0, fps: rate.rawValue)
        }
        if layouts.count == key.pictures.count, Set(layouts) == Set(key.pictures.values.map {
            PreparedVideoLayout(first: $0.first, count: $0.count, fps: $0.fps)
        }) {
            return Self(key: key, indexed: true)
        }
        guard let spans = spans(layouts, request: inputs.request),
              let plan = PreparedVideoPlan(request: inputs.request, dimensions: inputs.canvasSize,
                cursors: cursors.mapValues(\.metrics), exactSpans: spans, fingerprintOrigin: key.namespace.origin),
              let aligned = try PreparedMovieKey(plan: plan, request: inputs.request, audio: .init(inputs.media))
        else { return Self(key: key) }
        return Self(key: aligned, indexed: true, replacing: key)
    }

    private static func syncFrames(_ track: AVAssetTrack, count: Int, rate: OutputFrameRate) throws -> [Int]? {
        guard let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder() else { return nil }
        let origin = cursor.presentationTimeStamp
        var sync: [Int] = []
        var seen = Array(repeating: false, count: count)
        var decoded = 0, largest = -1
        repeat {
            if decoded.isMultiple(of: 512) { try Task.checkCancellation() }
            let local = cursor.presentationTimeStamp - origin
            let time = local.convertScale(Int32(rate.rawValue), method: .default)
            guard time.isNumeric, time == local, time.value >= 0, time.value < count else { return nil }
            let frame = Int(time.value)
            guard !seen[frame] else { return nil }
            if cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue {
                // No frame from either side may be reordered across the cut.
                guard frame == decoded, largest == frame - 1 else { return nil }
                sync.append(frame)
            }
            seen[frame] = true
            largest = max(largest, frame)
            decoded += 1
        } while cursor.stepInDecodeOrder(byCount: 1) == 1
        return decoded == count && sync.first == 0 ? sync : nil
    }

    /// Only a complete frame grid can return the original movie.
    /// The interval planner handles trims, appends and other partial hits.
    static func spans(_ layouts: [PreparedVideoLayout], request: EditorExportRequest) -> [PreparedVideoSpan]? {
        let duration = request.mediaPlan.outputDuration
        let rate = request.project.exportSettings.frameRate
        guard !layouts.isEmpty, let total = try? OutputFrameSchedule(duration: duration, frameRate: rate).frameCount
        else { return nil }
        var result: [PreparedVideoSpan] = []
        var first = 0
        for layout in layouts.sorted(by: { $0.first < $1.first }) {
            guard layout.isValid, layout.fps == rate.rawValue, layout.first == first else { return nil }
            let end = first + layout.count
            guard end <= total, let span = try? PreparedVideoSpan.covering(first: first, count: layout.count,
                end: end == total ? duration : Double(end) / Double(rate.rawValue), rate: rate) else { return nil }
            result.append(span)
            first = end
        }
        return first == total ? result : nil
    }
}

extension PreparedVideoPlan {
    /// Choose the most reusable layout. An earlier file may contain larger
    /// sections than the individual fragments saved around an edited caption.
    static func resolve(request: EditorExportRequest, dimensions: CGSize, cursors: [CursorAssetID: CursorAssetMetrics],
                        history: [String: PreparedVideoLayout], sections: [String: PreparedVideoLayout],
                        previous: [String: PreparedVideoLayout] = [:], shortSectionsIn: Range<TimeInterval>? = nil,
                        fingerprintOrigin: PreparedVideoOwner? = nil) -> Self? {
        // Prefer the original layout of either completed movie on a full
        // hit. Resolving partial/shifted coverage then uses both histories,
        // including stand-alone pictures from prior preparation passes.
        for sections in [sections, previous] where !sections.isEmpty {
            guard let spans = PreparedMovieIndex.spans(Array(sections.values), request: request),
                  let packed = Self(request: request, dimensions: dimensions, cursors: cursors,
                                    history: sections, exactSpans: spans, fingerprintOrigin: fingerprintOrigin) else { continue }
            if packed.parts.allSatisfy({ part in
                guard let key = part.key else { return false }
                return sections[key.id] == key.layout
            }) { return packed }
        }
        return Self(request: request, dimensions: dimensions, cursors: cursors, history: history,
                    shortSectionsIn: shortSectionsIn, fingerprintOrigin: fingerprintOrigin)
    }
}
