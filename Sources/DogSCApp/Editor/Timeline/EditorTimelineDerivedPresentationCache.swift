import Foundation
import RecorderCore

struct EditorCameraSyncCurveSample: Equatable {
    let startsSubpath: Bool
    let outputTime: TimeInterval
    let offset: TimeInterval
}

/// The packing tolerance allows a very short clip to end just before
/// its predecessor. Prefix maxima keep both binary searches monotonic.
struct EditorTimelineOverlayRow: RandomAccessCollection {
    private struct Interval {
        let start: TimeInterval
        let maximumEnd: TimeInterval
    }

    let clips: [TimelineOverlayClip]
    private let intervals: [Interval]
    private let positions: [EditorSelection: Int]
    var startIndex: Int { clips.startIndex }
    var endIndex: Int { clips.endIndex }
    subscript(index: Int) -> TimelineOverlayClip { clips[index] }

    init(_ clips: [TimelineOverlayClip]) {
        self.clips = clips
        var positions: [EditorSelection: Int] = [:]
        var end = -TimeInterval.infinity
        intervals = clips.enumerated().map { index, clip in
            positions[clip.kind.selection(id: clip.id)] = index
            end = Swift.max(end, clip.timing.endTime)
            return Interval(start: clip.timing.startTime, maximumEnd: end)
        }
        self.positions = positions
    }

    func includes(_ selection: EditorSelection?) -> Bool {
        selection.flatMap { positions[$0] } != nil
    }

    func candidates(in range: ClosedRange<TimeInterval>, retaining targets: [EditorSelection]) -> [Int] {
        EditorTimelineViewportPresentation.visibleIntervalIndices(
            in: intervals, timeRange: range, startTime: \.start, endTime: \.maximumEnd,
            retainingIndices: targets.compactMap { positions[$0] }
        )
    }
}

/// Synchronous, non-observable memoization for full-document timeline values.
/// Native viewport movement and hover chrome can rebuild the SwiftUI body, but
/// they must not remap/sort every offscreen clip or publish another state
/// change from inside that body evaluation.
@MainActor
final class EditorTimelineDerivedPresentationCache {
    // MARK: Added-material lanes (EDT-061)

    private struct OverlayKey: Equatable {
        let effects: [ScreenEffectClip]
        let mosaics: [MosaicClip]
        let stickers: [StickerClip]
        let animations: [AnimationClip]
        let assets: [MediaAsset]
        let audio: [AudioClip]
        let subtitles: [SubtitleCue]
        let videos: [VideoClip]
        let recordingNames: [UUID: String]
    }
    private var overlayKey: OverlayKey?
    /// Bumps whenever the overlay clip list is rebuilt.
    private(set) var overlayGeneration: UInt64 = 0
    private var cachedOverlayClips: [TimelineOverlayClip] = []
    private var cachedLaneRows: [TimelineLane: [EditorTimelineOverlayRow]] = [:]

    private var overlayRevision: (session: EditorSessionID, revision: UInt64, preview: ProjectTimeline?)?

    func overlayClips(for store: EditorStore, reordering: ProjectTimeline? = nil) -> [TimelineOverlayClip] {
        // A reorder is read by many labels, heights and lanes in the same
        // layout pass. Different slots share a base revision but not a draft.
        // Pack committed rows only. The live timing is overlaid in viewportClips.
        // Observing interaction here would replace the entire scroll document
        // when a caption is picked up, even if no row has changed.
        let revision = (store.sessionID, store.projectRevision, reordering)
        if let overlayRevision, overlayRevision == revision { return cachedOverlayClips }
        overlayRevision = revision
        let base = store.project
        let timeline = reordering ?? base.timeline
        let key = OverlayKey(
            effects: timeline.screenEffectClips, mosaics: timeline.mosaicClips, stickers: timeline.stickerClips, animations: timeline.animationClips,
            assets: timeline.mediaAssets,
            audio: timeline.audioClips, subtitles: timeline.subtitleCues, videos: timeline.videoClips,
            recordingNames: Dictionary(uniqueKeysWithValues: base.additionalSources.map { ($0.id, $0.name) })
        )
        if overlayKey == key { return cachedOverlayClips }
        overlayKey = key
        overlayGeneration &+= 1
        cachedOverlayClips = buildOverlayTimelineClips(from: timeline, in: base)
        cachedLaneRows = [:]
        cachedLaneSummary = nil
        return cachedOverlayClips
    }

    /// Per-group counts and occupied layer/audio rows. Every clip view reads
    /// `trackScale`, which sums lane heights; deriving these from the full
    /// clip list on each read made one timeline body O(clips²).
    struct LaneSummary {
        let counts: [TimelinePostLane: Int]
        let visualLayers: [Int]
        let titleLayers: [Int]
        let pictureLayers: [Int]

        func layers(showTitles: Bool, showPictures: Bool) -> [Int] {
            switch (showTitles, showPictures) {
            case (true, true): visualLayers
            case (true, false): titleLayers
            case (false, true): pictureLayers
            case (false, false): []
            }
        }

        let audioLanes: [Int]
        let audibleLanes: Set<Int>
        let voiceoverLanes: Set<Int>
        let otherAudioLanes: Set<Int>
        let contents: [TimelineLane: Set<EditorTimelineHue>]

        func rows(forLayer index: Int) -> [TimelineLane] {
            guard contents[.titles(index)] != nil else { return [.layer(index)] }
            return contents[.layer(index)] == nil ? [.titles(index)] : [.titles(index), .layer(index)]
        }

        func destinationRow(layer: Int, title: Bool) -> TimelineLane {
            let desired: TimelineLane = title ? .titles(layer) : .layer(layer)
            return contents[desired] != nil ? desired : rows(forLayer: layer)[0]
        }
    }
    private var cachedLaneSummary: LaneSummary?

    /// Hidden post-lane groups, parsed once per stored string.
    private var hiddenLanesRaw: String?
    private var hiddenLanes: Set<String> = []

    func hiddenPostLanes(_ raw: String) -> Set<String> {
        if raw == hiddenLanesRaw { return hiddenLanes }
        hiddenLanesRaw = raw
        hiddenLanes = Set(raw.split(separator: ",").map(String.init))
        if hiddenLanes.remove(TimelinePostLane.layers.rawValue) != nil {
            hiddenLanes.insert(TimelinePostLane.layers.visibilityKey)
            hiddenLanes.insert(TimelinePostLane.titles.visibilityKey)
        }
        return hiddenLanes
    }

    /// Natural track height for one combination of visible lanes; every clip
    /// view reads `trackScale`, so this must not re-walk the lanes each time.
    struct NaturalHeightKey: Equatable {
        let recordingLane: Int?
        let tracks: Int
        let hidden: String
        let cameraSync: Bool
        let primary: CGFloat
        let motion: CGFloat
        let overlays: UInt64
    }
    private var naturalHeightKey: NaturalHeightKey?
    private var naturalHeight: CGFloat = 0

    func naturalTracksHeight(key: NaturalHeightKey, compute: () -> CGFloat) -> CGFloat {
        if naturalHeightKey == key { return naturalHeight }
        naturalHeightKey = key
        naturalHeight = compute()
        return naturalHeight
    }

    func laneSummary(for clips: [TimelineOverlayClip]) -> LaneSummary {
        if let cachedLaneSummary { return cachedLaneSummary }
        var counts: [TimelinePostLane: Int] = [:]
        // Resolve mixed rows, ordering and counts together, once per edit.
        var audible = Set<Int>()
        var voice = Set<Int>(), other = Set<Int>()
        var contents = [TimelineLane: Set<EditorTimelineHue>]()
        for clip in clips {
            let lane = clip.lane
            counts[lane.visibilityGroup, default: 0] += 1
            contents[lane, default: []].insert(clip.hue)
            if case let .audio(index) = lane {
                if !clip.isMuted { audible.insert(index) }
                if clip.isVoiceover { voice.insert(index) } else { other.insert(index) }
            }
        }
        let visual = Set(contents.keys.compactMap(\.visualLayer)).sorted(by: >)
        let audio = contents.keys.compactMap { if case let .audio(i) = $0 { i } else { nil } }
        let summary = LaneSummary(counts: counts, visualLayers: visual,
                                  titleLayers: visual.filter { contents[.titles($0)] != nil },
                                  pictureLayers: visual.filter { contents[.layer($0)] != nil },
                                  audioLanes: audio.sorted(), audibleLanes: audible,
                                  voiceoverLanes: voice, otherAudioLanes: other, contents: contents)
        cachedLaneSummary = summary
        return summary
    }

    /// Rows of one lane for the current clips (cleared when clips change).
    func laneRows(_ lane: TimelineLane, for store: EditorStore, reordering: ProjectTimeline? = nil) -> [EditorTimelineOverlayRow] {
        let clips = overlayClips(for: store, reordering: reordering)
        if let rows = cachedLaneRows[lane] { return rows }
        let rows = packLaneRows(lane, clips: clips).map(EditorTimelineOverlayRow.init)
        cachedLaneRows[lane] = rows
        return rows
    }

    struct PrimaryIndex {
        let generation: UInt64
        let ordinals: [UUID: Int]
        let recordingCounts: [UUID: Int]
        let positions: [UUID: Int]
    }
    private var primaryIndexEntry: (segments: [ResolvedRecordingSegment], index: PrimaryIndex)?

    func primaryIndex(for segments: [ResolvedRecordingSegment]) -> PrimaryIndex {
        if let entry = primaryIndexEntry, entry.segments == segments { return entry.index }
        var positions: [UUID: Int] = [:]
        var ordinals: [UUID: Int] = [:]
        var seen: [UUID: Int] = [:]
        for (index, segment) in segments.enumerated() {
            positions[segment.id] = index
            guard segment.media == nil else { continue }
            seen[segment.sourceID, default: 0] += 1
            ordinals[segment.id] = seen[segment.sourceID]
        }
        let result = PrimaryIndex(generation: (primaryIndexEntry?.index.generation ?? 0) &+ 1,
                                  ordinals: ordinals, recordingCounts: seen, positions: positions)
        primaryIndexEntry = (segments, result)
        return result
    }

    private struct RecordingMarkerInput: Equatable {
        let markers: [RecordingMarker]
        let map: TimelineMap
    }
    private var markerInput: RecordingMarkerInput?
    private var mappedMarkers: [EditorRecordingMarker] = []
    private var markerIntervals: [(start: TimeInterval, maximumEnd: TimeInterval)] = []

    func recordingMarkers(_ markers: [RecordingMarker], map: TimelineMap) -> [EditorRecordingMarker] {
        let input = RecordingMarkerInput(markers: markers, map: map)
        guard markerInput != input else { return mappedMarkers }
        markerInput = input
        mappedMarkers = EditorRecordingMarker.mapped(markers, in: map)
        var end: TimeInterval = 0
        markerIntervals = mappedMarkers.map {
            end = max(end, $0.outputEnd)
            return ($0.outputTime, end)
        }
        return mappedMarkers
    }

    func visibleMarkers(_ markers: [RecordingMarker], map: TimelineMap,
                        within range: ClosedRange<TimeInterval>, draft: EditorRecordingMarker?) -> [EditorRecordingMarker] {
        let mapped = recordingMarkers(markers, map: map)
        let candidates = EditorTimelineViewportPresentation.visibleIntervalIndices(
            in: markerIntervals, timeRange: range, startTime: \.start, endTime: \.maximumEnd)
        var visible = candidates.compactMap { index -> EditorRecordingMarker? in
            let item = mapped[index]
            return item.id != draft?.id && item.range.overlaps(range) ? item : nil
        }
        // Keep the moving button on top with a stable identity. It must
        // not truncate its own label or reorder the others as it crosses.
        if let draft { visible.append(draft) }
        return visible
    }

    private struct WaveformPlanInput: Equatable {
        let sequence: SourceSequence
        let sources: [UUID: RecordingSourceMedia]
    }
    private var waveformPlanInput: WaveformPlanInput?
    private struct WaveformPlanKey: Equatable {
        let session: EditorSessionID
        let revision: UInt64
        let generation: UInt64
        let segments: [ResolvedRecordingSegment]
    }
    private var waveformPlanFastKey: WaveformPlanKey?
    private var waveformPlan: ProjectTimelineMediaPlan?

    /// Pure media-time math over the existing PCM data. A ripple draft must
    /// move every following audio slice with the same displayed segment map.
    func waveformPlan(
        for store: EditorStore,
        generation: UInt64,
        segments: [ResolvedRecordingSegment],
        sources: () -> [UUID: RecordingSourceMedia]
    ) -> ProjectTimelineMediaPlan? {
        // A microphone offset can change while the old prepared generation
        // is still on screen, even with an identical segment sequence.
        let key = WaveformPlanKey(session: store.sessionID, revision: store.projectRevision,
                                  generation: generation, segments: segments)
        if key == waveformPlanFastKey { return waveformPlan }
        // Keep `media`: an inserted clip (black, an opening, a video) has no
        // recording sound. Dropping it made its file time read as recording
        // time (a waveform under black) or collide with the recording's own
        // range, which failed the whole plan and blanked every waveform.
        let resolvedSources = sources()
        let sequence = SourceSequence.edited(segments.map {
            RecordingSegment(id: $0.id, sourceStart: $0.sourceStart,
                             sourceDuration: $0.sourceDuration, playbackRate: $0.playbackRate, media: $0.media, sourceID: $0.sourceID, sceneStyle: $0.sceneStyle)
        })
        let input = WaveformPlanInput(sequence: sequence, sources: resolvedSources)
        if input != waveformPlanInput {
            waveformPlanInput = input
            waveformPlan = try? ProjectTimelineMediaPlan(sourceSequence: sequence, sources: resolvedSources)
        }
        waveformPlanFastKey = key
        return waveformPlan
    }

    private struct TimelineMapInput: Equatable {
        let sourceSequence: SourceSequence
        let sourceDurations: [UUID: TimeInterval]
    }

    private struct ZoomInput: Equatable {
        let animations: [ZoomAnimationClip]
        let duration: TimeInterval
    }

    private struct ScreenMotionInput: Equatable {
        let clips: [ScreenMotionClip]
        let duration: TimeInterval
    }

    private struct CameraMotionInput: Equatable {
        let clips: [CameraMotionClip]
        let duration: TimeInterval
    }

    private struct CameraSyncPathInput: Equatable {
        let map: TimelineMap
        let sourceID: UUID?
        let anchors: [MediaSyncAnchor]
    }

    private var zoomInput: ZoomInput?
    private var zoomSegments: [TimelineZoomSegment] = []
    private(set) var zoomProfiles: [UUID: TimelineZoomProfile] = [:]
    private var zoomSegmentIndicesByID: [UUID: Int] = [:]
    private var screenMotionInput: ScreenMotionInput?
    private var screenMotionClips: [EditorMotionTimelineClip] = []
    private var screenMotionClipIndicesByID: [UUID: Int] = [:]
    private var cameraMotionInput: CameraMotionInput?
    private var cameraMotionClips: [EditorMotionTimelineClip] = []
    private var cameraMotionClipIndicesByID: [UUID: Int] = [:]
    private var primaryJunctionMap: TimelineMap?
    private var junctionAudio: [UUID: PrimarySegmentAudioOverrides] = [:]
    private var primaryJunctions: [EditorTimelineSegmentJunction] = []
    private var syncAnchorsInput: [MediaSyncAnchor]?
    private var syncCurve = MediaSyncAnchorCurve([])
    private var syncDisplayRange: TimeInterval = 0.118
    private var syncPathInput: CameraSyncPathInput?
    private var syncPathSamples: [EditorCameraSyncCurveSample] = []

    private var overview: (revision: UInt64, duration: Double, segments: [ResolvedRecordingSegment],
                           markers: [EditorOverviewMarker])?

    /// An overview is a map of the committed edit. Keep it stable while
    /// moving the viewport, scrubbing and previewing an uncommitted drag.
    func overviewMarkers(for store: EditorStore, segments: [ResolvedRecordingSegment],
                         duration: Double) -> [EditorOverviewMarker] {
        let revision = store.timelineRevision
        guard duration > 0 else { return [] }
        if let overview, overview.revision == revision, overview.duration == duration,
           overview.segments == segments { return overview.markers }
        var result: [EditorOverviewMarker] = []
        func mark(_ start: Double, _ end: Double, _ hue: EditorTimelineHue) {
            guard end > start, end > 0, start < duration else { return }
            result.append(.init(start: start / duration, end: end / duration, hue: hue))
        }
        let timeline = store.project.timeline
        for clip in segments { mark(clip.outputStart, clip.outputEnd, .primary) }
        for clip in timeline.subtitleCues { mark(clip.timing.startTime, clip.timing.endTime, .subtitle) }
        for clip in timeline.videoClips { mark(clip.timing.startTime, clip.timing.endTime, .overlay) }
        for clip in timeline.animationClips { mark(clip.timing.startTime, clip.timing.endTime, .animation) }
        for clip in timeline.stickerClips { mark(clip.timing.startTime, clip.timing.endTime, .picture) }
        for clip in timeline.zoomClips { mark(clip.startTime, clip.endTime, .zoom) }
        for clip in timeline.screenMotionClips { mark(clip.timing.startTime, clip.timing.endTime, .motion3D) }
        for clip in timeline.cameraMotionClips { mark(clip.timing.startTime, clip.timing.endTime, .cameraMotion) }
        for clip in timeline.screenEffectClips { mark(clip.timing.startTime, clip.timing.endTime, .screenEffect) }
        for clip in timeline.mosaicClips { mark(clip.timing.startTime, clip.timing.endTime, .region) }
        for clip in timeline.audioClips { mark(clip.timing.startTime, clip.timing.endTime, clip.kind == .effect ? .soundEffect : .audio) }
        overview = (revision, duration, segments, result)
        return result
    }

    private var timelineMapInput: TimelineMapInput?
    private var resolvedTimelineMap: TimelineMap?

    func timelineMap(
        sourceSequence: SourceSequence,
        sourceDurations: [UUID: TimeInterval]
    ) -> TimelineMap? {
        let nextInput = TimelineMapInput(
            sourceSequence: sourceSequence,
            sourceDurations: sourceDurations
        )
        guard timelineMapInput != nextInput else { return resolvedTimelineMap }
        timelineMapInput = nextInput
        resolvedTimelineMap = try? TimelineMap(
            sourceSequence: sourceSequence,
            sourceDurations: sourceDurations
        )
        return resolvedTimelineMap
    }

    func zoomSegments(
        animations: [ZoomAnimationClip],
        duration: TimeInterval
    ) -> [TimelineZoomSegment] {
        let nextInput = ZoomInput(animations: animations, duration: duration)
        if zoomInput != nextInput {
            zoomInput = nextInput
            zoomProfiles = Dictionary(animations.map { ($0.id, TimelineZoomProfile($0)) }, uniquingKeysWith: { _, last in last })
            zoomSegments = EditorTimelineMath.zoomSegments(
                from: animations,
                duration: duration
            )
            zoomSegmentIndicesByID = Dictionary(
                uniqueKeysWithValues: zoomSegments.indices.map {
                    (zoomSegments[$0].id, $0)
                }
            )
        }
        return zoomSegments
    }

    func zoomSegmentIndex(for id: UUID?) -> Int? {
        id.flatMap { zoomSegmentIndicesByID[$0] }
    }

    func screenMotionClips(
        clips: [ScreenMotionClip],
        duration: TimeInterval
    ) -> [EditorMotionTimelineClip] {
        let nextInput = ScreenMotionInput(clips: clips, duration: duration)
        if screenMotionInput != nextInput {
            screenMotionInput = nextInput
            screenMotionClips = clips
                .map {
                    EditorMotionTimelineClip(
                        id: $0.id,
                        timing: $0.timing,
                        track: .screen,
                        groupID: $0.groupID
                    )
                }
                .filter { $0.timing.endTime > 0 && $0.timing.startTime < duration }
                .sorted(by: Self.motionOrder)
            screenMotionClipIndicesByID = Dictionary(
                uniqueKeysWithValues: screenMotionClips.indices.map {
                    (screenMotionClips[$0].id, $0)
                }
            )
        }
        return screenMotionClips
    }

    func screenMotionClipIndex(for id: UUID?) -> Int? {
        id.flatMap { screenMotionClipIndicesByID[$0] }
    }

    func cameraMotionClips(
        clips: [CameraMotionClip],
        duration: TimeInterval
    ) -> [EditorMotionTimelineClip] {
        let nextInput = CameraMotionInput(clips: clips, duration: duration)
        if cameraMotionInput != nextInput {
            cameraMotionInput = nextInput
            cameraMotionClips = clips
                .map {
                    EditorMotionTimelineClip(
                        id: $0.id,
                        timing: $0.timing,
                        track: .camera,
                        groupID: $0.groupID,
                        cameraTarget: $0.target
                    )
                }
                .filter { $0.timing.endTime > 0 && $0.timing.startTime < duration }
                .sorted(by: Self.motionOrder)
            cameraMotionClipIndicesByID = Dictionary(
                uniqueKeysWithValues: cameraMotionClips.indices.map {
                    (cameraMotionClips[$0].id, $0)
                }
            )
        }
        return cameraMotionClips
    }

    func cameraMotionClipIndex(for id: UUID?) -> Int? {
        id.flatMap { cameraMotionClipIndicesByID[$0] }
    }

    func segmentJunctions(for map: TimelineMap, audio: [UUID: PrimarySegmentAudioOverrides]) -> [EditorTimelineSegmentJunction] {
        if primaryJunctionMap != map || junctionAudio != audio {
            primaryJunctionMap = map
            junctionAudio = audio
            primaryJunctions = EditorPrimaryTimelinePresentation.segmentJunctions(from: map, audio: audio)
        }
        return primaryJunctions
    }

    func cameraSyncCurve(for anchors: [MediaSyncAnchor]) -> MediaSyncAnchorCurve {
        prepareCameraSyncPresentation(for: anchors)
        return syncCurve
    }

    func cameraSyncDisplayRange(for anchors: [MediaSyncAnchor]) -> TimeInterval {
        prepareCameraSyncPresentation(for: anchors)
        return syncDisplayRange
    }

    func cameraSyncPathSamples(
        map: TimelineMap,
        sourceID: UUID?,
        anchors: [MediaSyncAnchor]
    ) -> [EditorCameraSyncCurveSample] {
        let nextInput = CameraSyncPathInput(map: map, sourceID: sourceID, anchors: anchors)
        guard syncPathInput != nextInput else { return syncPathSamples }
        syncPathInput = nextInput

        let curve = cameraSyncCurve(for: anchors)
        var samples: [EditorCameraSyncCurveSample] = []
        samples.reserveCapacity(map.segments.count * 2 + curve.anchors.count)
        for segment in map.segments where segment.media == nil && segment.sourceID == sourceID {
            samples.append(EditorCameraSyncCurveSample(
                startsSubpath: true,
                outputTime: segment.outputStart,
                offset: curve.offset(atSourceTime: segment.sourceStart)
            ))

            var anchorIndex = Self.firstAnchorIndex(
                after: segment.sourceStart,
                in: curve.anchors
            )
            while anchorIndex < curve.anchors.count {
                let anchor = curve.anchors[anchorIndex]
                guard anchor.sourceTime < segment.sourceEnd else { break }
                samples.append(EditorCameraSyncCurveSample(
                    startsSubpath: false,
                    outputTime: segment.outputStart
                        + (anchor.sourceTime - segment.sourceStart) / segment.playbackRate,
                    offset: curve.offset(atSourceTime: anchor.sourceTime)
                ))
                anchorIndex += 1
            }

            samples.append(EditorCameraSyncCurveSample(
                startsSubpath: false,
                outputTime: segment.outputEnd,
                offset: curve.offset(atSourceTime: segment.sourceEnd)
            ))
        }
        syncPathSamples = samples
        return samples
    }


    private func prepareCameraSyncPresentation(for anchors: [MediaSyncAnchor]) {
        guard syncAnchorsInput != anchors else { return }
        syncAnchorsInput = anchors
        syncCurve = MediaSyncAnchorCurve(anchors)
        syncDisplayRange = max(anchors.lazy.map { abs($0.offset) }.max() ?? 0, 0.100) * 1.18
    }

    private static func firstAnchorIndex(
        after sourceTime: TimeInterval,
        in anchors: [MediaSyncAnchor]
    ) -> Int {
        var lower = 0
        var upper = anchors.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if anchors[middle].sourceTime <= sourceTime {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower
    }

    private static func motionOrder(
        _ lhs: EditorMotionTimelineClip,
        _ rhs: EditorMotionTimelineClip
    ) -> Bool {
        lhs.timing.startTime == rhs.timing.startTime
            ? lhs.id.uuidString < rhs.id.uuidString
            : lhs.timing.startTime < rhs.timing.startTime
    }
}
