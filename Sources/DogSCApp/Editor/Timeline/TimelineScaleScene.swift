import AppKit
import RecorderCore
import SwiftUI

/// Scrolling a bucket only invalidates the lanes that consume it. Keeping
/// these properties in @State at the workspace root caused every scale
/// commit to lay out the entire toolbar, label column and editing surface.
@MainActor @Observable
final class TimelineSettledViewport {
    var zoom: Double
    @ObservationIgnored var width: CGFloat = 1
    var visible: ClosedRange<CGFloat> = 0...1

    init(_ zoom: Double) { self.zoom = zoom }
}

/// The live thumb and readout track native viewport changes. The editing
/// document and controls observe settledZoom when the gesture finishes.
@MainActor
final class TimelineScaleControl {
    let slider: EditorSliderPosition
    let viewport: TimelineSettledViewport
    lazy var primaryWaveform = WaveformEnvelopeModel()
    weak var readout: TimelineScaleReadout.Label?
    var level: Double {
        didSet {
            slider.fraction = Self.fraction(level)
            readout?.show(level)
        }
    }

    init(_ level: Double) {
        self.level = level
        viewport = TimelineSettledViewport(level)
        slider = EditorSliderPosition(Self.fraction(level))
    }

    private static func fraction(_ zoom: Double) -> Double {
        log(EditorTimelineZoomPolicy.clamped(zoom)) / log(EditorTimelineZoomPolicy.maximum)
    }
}

extension EditorTimelineView {
    func scaleScene(width: CGFloat) -> TimelineScaleScene {
        let segments = primaryDisplaySegments
        let layout = agentTimelineLayout(duration: timelineDuration, width: width)
        let ordinals = derivedPresentationCache.primaryIndex(for: segments).ordinals
        let waveform = showsClipWaveforms ? clipWaveforms(
            width: 8192, outputStart: 0, outputDuration: timelineDuration, sourceSegments: segments
        ).request : nil
        return TimelineScaleScene(
            layout: layout, segments: segments, markers: recordingMarkers, selectedMarkerID: editorStore.timelineMarkerSelection,
            scaleHeight: timelineScaleHeight,
            active: multiSelection.union([editorStore.selection].compactMap { $0 }),
            primarySelection: editorStore.scenePresetPreviewSegmentIDs ?? selectedPrimarySegmentIDs,
            bands: rulerSelection(), zoom: timelineZoomSegments, profiles: derivedPresentationCache.zoomProfiles,
            screen: screenMotionTimelineClips,
            camera: cameraMotionTimelineClips, waveform: waveform,
            currentEnvelope: waveform == nil ? nil : zoomControl.primaryWaveform.displayed, media: mediaSession,
            inputs: timelineFiles?.inputs ?? [:], label: { index in
                let segment = segments[index]
                return primaryTitle(index: index, segment: segment, segmentsCount: segments.count,
                                    sourceOrdinal: ordinals[segment.id])
            }, length: timelineClipLength
        )
    }
}

/// A read-only description of the current edit. No AVAsset inspection,
/// decoding, document mutation or media requests on the scale gesture path.
@MainActor
struct TimelineScaleScene {
    var layout: AgentTimelineLayout
    var segments: [ResolvedRecordingSegment]
    var markers: [EditorRecordingMarker]
    var selectedMarkerID: String? = nil
    let scaleHeight: CGFloat
    let active: Set<EditorSelection>
    let primarySelection: Set<UUID>
    let bands: [TimelineSelectionBand]
    var zoom: [TimelineZoomSegment]
    var profiles: [UUID: TimelineZoomProfile]
    var screen: [EditorMotionTimelineClip]
    var camera: [EditorMotionTimelineClip]
    let waveform: WaveformEnvelopeRequest?
    let currentEnvelope: WaveformEnvelopeResult?
    let media: EditorMediaSession
    let inputs: [String: EditorMediaInput]
    var label: (Int) -> (String, Color?)
    let length: (Double) -> String
}

/// Reference the editor's existing inserted-clip thumbnails without creating
/// another image cache or holding onto a project once its views are closed.
@MainActor
final class TimelineInsertedPictures {
    static let shared = TimelineInsertedPictures()
    private struct Entry {
        let version: EditorMediaFileVersion
        let media: InsertedMedia
        let time: Double
        weak var image: NSImage?
    }
    private var entries: [Entry] = []

    func store(_ image: NSImage, version: EditorMediaFileVersion, media: InsertedMedia, time: Double) {
        if entries.contains(where: { $0.image === image && $0.version == version && $0.time == time
            && $0.media.properties == media.properties && $0.media.elementEdits == media.elementEdits }) { return }
        if entries.count >= 600 {
            entries.removeAll { $0.image == nil }
            if entries.count >= 600 { entries.removeFirst(100) }
        }
        entries.append(.init(version: version, media: media, time: time, image: image))
    }

    // New views for the hovered or selected cut can reuse an already visible
    // tile even while playback suspends background frame requests.
    func cached(version: EditorMediaFileVersion, media: InsertedMedia, time: Double) -> NSImage? {
        let tick = Int(time * 10)
        for entry in entries.reversed() where entry.version == version
            && (media.stillRole != nil || Int(entry.time * 10) == tick)
            && entry.media.properties == media.properties && entry.media.elementEdits == media.elementEdits {
            if let image = entry.image { return image }
        }
        return nil
    }

    func samples(version: EditorMediaFileVersion, media: InsertedMedia) -> [Int64: CGImage] {
        var samples: [Int64: CGImage] = [:]
        for entry in entries where entry.version == version && entry.media.properties == media.properties
            && entry.media.elementEdits == media.elementEdits {
            if let image = entry.image?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                samples[Int64(entry.time * 600)] = image
            }
        }
        return samples
    }
}

struct TimelineScalePictures {
    let aspect: CGSize?
    private let frames: [(key: Int64, value: CGImage)]

    init(size: CGSize?, frames: [Int64: CGImage]) {
        aspect = size
        self.frames = frames.sorted { $0.key < $1.key }
    }

    func nearest(_ time: Int64, in segment: ResolvedRecordingSegment) -> (key: Int64, value: CGImage)? {
        nearest(time, start: segment.sourceStart, duration: segment.sourceDuration,
                still: segment.media?.stillRole != nil)
    }

    func nearest(_ time: Int64, start sourceStart: Double, duration: Double,
                 still: Bool) -> (key: Int64, value: CGImage)? {
        guard !frames.isEmpty else { return nil }
        if still { return frames.first }
        var low = 0, high = frames.count
        while low < high {
            let middle = (low + high) / 2
            if frames[middle].key < time { low = middle + 1 } else { high = middle }
        }
        let a = max(low - 1, 0)
        let b = min(low, frames.count - 1)
        let start = sourceStart * 600
        let end = (sourceStart + duration) * 600
        func valid(_ i: Int) -> Bool { Double(frames[i].key) >= start && Double(frames[i].key) < end }
        if valid(a), !valid(b) || time - frames[a].key <= frames[b].key - time { return frames[a] }
        return valid(b) ? frames[b] : nil
    }
}
