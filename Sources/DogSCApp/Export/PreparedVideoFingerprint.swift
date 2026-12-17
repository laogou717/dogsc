import CryptoKit
import Foundation
import RecorderCore

/// Keep floating-point arithmetic noise from turning a split followed by
/// a join into a new frame. A one-frame or sub-frame edit is still distinct.
private func pictureTime(_ seconds: Double) -> Double {
    let ticks = (seconds * 1_000_000_000).rounded()
    return ticks == 0 ? 0 : ticks / 1_000_000_000
}

struct PreparedVideoLayout: Codable, Hashable, Sendable {
    let first: Int
    let count: Int
    let fps: Int

    /// An index hint, never proof of a hit. This records where to try the
    /// first frame after ripple edits without storing filenames or text.
    struct Anchor: Codable, Hashable, Sendable {
        let source: String
        let time: Double

        static func source(of segment: ResolvedRecordingSegment) -> String {
            guard let path = segment.media?.path else { return segment.sourceID.uuidString }
            return Data(SHA256.hash(data: Data(path.utf8))).base64EncodedString()
        }

        init(segment: ResolvedRecordingSegment, at outputTime: Double) {
            source = Self.source(of: segment)
            time = pictureTime(segment.sourceStart + (outputTime - segment.outputStart) * segment.playbackRate)
        }
    }
    var anchor: Anchor?

    // Never do range arithmetic on unchecked offsets from a disk index.
    var isValid: Bool {
        guard OutputFrameRate(rawValue: fps) != nil else { return false }
        return first >= 0 && first < fps * 86_400 && count > 0 && count <= fps * 11
    }
}

/// The same picture can occur twice in a programme. Keep the presentation
/// address in its public ID, and authenticate the content at the old address
/// before reading an indexed piece from there.
struct PreparedPicture {
    let digest: SHA256.Digest

    func id(at frame: Int) -> String {
        var hash = SHA256()
        hash.update(data: Data(digest))
        var address = UInt64(frame).bigEndian
        withUnsafeBytes(of: &address) { hash.update(bufferPointer: $0) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Preserve the existing on-disk picture and soundtrack addresses even for
/// movies made before rename support. Only the digest sees the original root.
/// Current URLs and versions are still used for all file access and validation.
struct PreparedVideoNamespace: Sendable {
    let owner: PreparedVideoOwner?
    let origin: PreparedVideoOwner?

    init(owner: PreparedVideoOwner?, origin: PreparedVideoOwner?) {
        self.owner = owner
        self.origin = origin.flatMap { owner?.isSameDirectory(as: $0) == true ? $0 : nil }
    }

    func version(_ file: EditorMediaFileVersion) -> EditorMediaFileVersion {
        guard let owner, let origin else { return file }
        return file.rebased(from: owner.path, to: origin.path)
    }
}

/// Hash each recording once, then describe only what can affect a section.
/// The separate sound digest stays on the complete, absolute edit clock.
struct PreparedVideoFingerprint {
    private struct Cursor: Encodable {
        let name: String
        let hotspot: CursorAssetPoint
        let size: CursorAssetSize
        let color: HexColor
        let referenceHeight: Double
    }

    private let encoder: JSONEncoder
    private let shared: SHA256
    private let recordings: [UUID: Data]
    private let pointerSources: Set<UUID>
    private let map: TimelineMap
    private let pointer: ProjectPointerTrack
    private let namespace: PreparedVideoNamespace
    let sourceSignature: Data

    init(dimensions: CGSize, cursors: [CursorAssetID: CursorAssetMetrics], namespace: PreparedVideoNamespace,
         plan: ProjectTimelineMediaPlan) throws {
        self.namespace = namespace
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        self.encoder = encoder
        map = plan.timelineMap
        pointer = plan.pointer
        var hash = SHA256()
        try hash.append(["picture-v3", Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
                         Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""],
                        using: encoder)
        try hash.append(namespace.origin ?? namespace.owner, using: encoder)
        var sound = hash
        try hash.append(dimensions, using: encoder)
        for (id, cursor) in cursors.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            try hash.append(Cursor(name: id.rawValue, hotspot: cursor.hotspot, size: cursor.intrinsicSize,
                                   color: cursor.clickColor, referenceHeight: cursor.scaleReferenceHeight), using: encoder)
        }
        shared = hash

        var recordings: [UUID: Data] = [:]
        var pointerSources = Set<UUID>()
        for (id, source) in plan.sources.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            try Task.checkCancellation()
            var picture = SHA256()
            var manifest = source.manifest
            manifest?.microphone = nil
            try picture.append(manifest, using: encoder)
            let visible: [MediaTimeRange?] = [source.videoRange, source.cameraRange]
            try picture.append(visible.map { $0.map { [$0.start, $0.duration] } }, using: encoder)
            if !source.pointerEvents.isEmpty { pointerSources.insert(id) }
            try picture.append(source.pointerEvents, using: encoder)
            recordings[id] = Data(picture.finalize())

            try sound.append(id, using: encoder)
            try sound.append(source.manifest, using: encoder)
            let audible: [MediaTimeRange?] = [source.videoRange, source.systemAudioRange, source.microphoneRange]
            try sound.append(audible.map { $0.map { [$0.start, $0.duration] } }, using: encoder)
        }
        self.recordings = recordings
        self.pointerSources = pointerSources
        for cut in plan.timelineMap.segments {
            try Task.checkCancellation()
            try sound.append([cut.id, cut.sourceID], using: encoder)
            try sound.append([pictureTime(cut.sourceStart), pictureTime(cut.sourceDuration),
                              cut.playbackRate, pictureTime(cut.outputStart)], using: encoder)
            try sound.append(cut.media, using: encoder)
        }
        sourceSignature = Data(sound.finalize())
    }

    func picture(span: PreparedVideoSpan, project: RecorderProject, cuts: ArraySlice<ResolvedRecordingSegment>,
                 contextStart: Double, versions: Set<EditorMediaFileVersion>) throws -> PreparedPicture {
        var hash = shared
        let start = span.range.start
        let end = span.range.end + 1
        try hash.append(span.frameCount, using: encoder)
        try hash.append(pictureTime(span.range.duration), using: encoder)
        let opening = project.openingSequence.isEnabled && start < project.openingSequence.duration
        var fixed = opening
        let followsPointer = project.timeline.zoomClips.contains { $0.origin == .automatic }
            || project.timeline.screenMotionClips.contains { $0.origin == .automatic }
        var sampleCursor = false
        for cut in cuts {
            if let recording = recordings[cut.sourceID], cut.media == nil { hash.update(data: recording) }
            // Automatic camera motion integrates pointer history. For other
            // takes compare the cursor that is actually drawn after smoothing
            // and idle hiding, even across a deleted interval.
            let hasPointer = cut.media == nil && pointerSources.contains(cut.sourceID)
            let needsWholeTake = followsPointer && hasPointer
            if hasPointer && !needsWholeTake && !sampleCursor,
               !pointer.hidesCursor(throughout: span.range, style: cut.sceneStyle?.cursor ?? project.cursorStyle) {
                sampleCursor = true
            }
            let lower = needsWholeTake ? cut.outputStart : max(cut.outputStart, contextStart)
            let upper = needsWholeTake ? cut.outputEnd : min(cut.outputEnd, end)
            let source = cut.sourceStart + (lower - cut.outputStart) * cut.playbackRate
            try hash.append(cut.sourceID, using: encoder)
            try hash.append([pictureTime(lower - start), pictureTime(upper - start),
                             pictureTime(source), cut.playbackRate], using: encoder)
            try hash.append(cut.media, using: encoder)
            try hash.append(cut.sceneStyle, using: encoder)
            try hash.append(cut.crop, using: encoder)
            if (cut.sceneStyle?.canvas ?? project.canvas).backgroundSource.usesProgrammeClock { fixed = true }
        }
        if !followsPointer {
            let samples = sampleCursor ? try visibleCursor(span, project: project) : Data()
            hash.update(data: Data(SHA256.hash(data: samples)))
        }
        // A moving background is sampled on the programme clock, even
        // when all other content moved exactly with the source recording.
        if fixed { try hash.append(span.firstFrame, using: encoder) }
        var local = project
        let boundaries = local.timeline.makeRelative(to: span, fps: project.exportSettings.frameRate.rawValue)
        try hash.append(boundaries, using: encoder)
        try hash.append(local, using: encoder)
        try hash.append(versions.map(namespace.version).sorted { $0.standardizedPath < $1.standardizedPath }, using: encoder)
        return PreparedPicture(digest: hash.finalize())
    }

    /// Store only the digest. Include the exact local frame, visual pose,
    /// recorded shape and click state for each visible cursor. Long idle
    /// intervals require only the activity lookup above.
    private func visibleCursor(_ span: PreparedVideoSpan, project: RecorderProject) throws -> Data {
        let fps = Double(project.exportSettings.frameRate.rawValue)
        var data = Data()
        for offset in 0..<span.frameCount {
            if offset.isMultiple(of: 64) { try Task.checkCancellation() }
            let time = Double(span.firstFrame + offset) / fps
            guard let cut = map.segment(atOutputTime: time), cut.media == nil,
                  let sample = pointer.evaluation(at: time, motion: cut.sceneStyle?.motion ?? project.motion,
                      style: cut.sceneStyle?.cursor ?? project.cursorStyle).cursor else { continue }
            let shape = sample.recordedCursorAssetID?.rawValue.utf8
            let numbers = [Double(offset), pictureTime(sample.location.x), pictureTime(sample.location.y),
                           pictureTime(sample.rotationRadians), pictureTime(sample.pressScale),
                           pictureTime(sample.clickPhase?.progress ?? -1), sample.isClicking ? 1 : 0,
                           Double(shape?.count ?? -1)]
            numbers.withUnsafeBytes { data.append(contentsOf: $0) }
            if let shape { data.append(contentsOf: shape) }
        }
        return data
    }
}

private extension BackgroundSource {
    var usesProgrammeClock: Bool {
        if case .dynamicFlow = self { return true }
        return isVideo
    }
}

private extension ProjectTimeline {
    /// Only used on a copy sent to the hasher. A clip already under way
    /// legitimately starts before zero on this local clock.
    mutating func makeRelative(to span: PreparedVideoSpan, fps: Int) -> [Double] {
        // A start or end just above an exact frame can round to that frame
        // when converted to local time. Preserve the original inclusive start
        // and exclusive end decisions made on the renderer's frame grid.
        var boundaries: [Double] = []
        func record(_ time: Double, caption: Bool = false) {
            let nearest = (time * Double(fps)).rounded()
            let sample = nearest / Double(fps)
            let clock = caption ? SubtitleCue.lookupTime(at: sample) : sample
            let first = clock < time ? nearest + 1 : nearest
            let local = min(max(first - Double(span.firstFrame), 0), Double(span.frameCount))
            boundaries.append(local == 0 ? 0 : local)
        }
        func shifted(_ time: Double) -> Double {
            record(time)
            return pictureTime(time - span.range.start)
        }
        func shiftedTiming(_ timing: OverlayTiming, caption: Bool = false) -> OverlayTiming {
            record(timing.startTime, caption: caption)
            record(timing.endTime, caption: caption)
            return OverlayTiming(startTime: pictureTime(timing.startTime - span.range.start),
                                 duration: pictureTime(timing.duration))
        }
        for i in subtitleCues.indices { subtitleCues[i].timing = shiftedTiming(subtitleCues[i].timing, caption: true) }
        for i in mosaicClips.indices { mosaicClips[i].timing = shiftedTiming(mosaicClips[i].timing) }
        for i in stickerClips.indices { stickerClips[i].timing = shiftedTiming(stickerClips[i].timing) }
        for i in animationClips.indices { animationClips[i].timing = shiftedTiming(animationClips[i].timing) }
        videoClips = videoClips.map { clip in
            var local = clip
            local.timing = shiftedTiming(clip.timing)
            return local
        }
        func shiftedTransition(_ timing: TransitionTiming) -> TransitionTiming {
            var local = timing
            local.startTime = shifted(timing.startTime)
            record(timing.endTime)
            record(timing.effectEndTime)
            return local
        }
        for i in screenMotionClips.indices { screenMotionClips[i].timing = shiftedTransition(screenMotionClips[i].timing) }
        for i in cameraMotionClips.indices { cameraMotionClips[i].timing = shiftedTransition(cameraMotionClips[i].timing) }
        for i in zoomClips.indices {
            zoomClips[i].startTime = shifted(zoomClips[i].startTime)
            zoomClips[i].endTime = shifted(zoomClips[i].endTime)
        }
        return boundaries
    }
}

private extension EditorExportRequest {
    var deliveryAudioClips: [AudioClip] {
        project.timeline.programAudioClips(audio: project.audio)
            + TimelineCompositionBuilder.insertedAudioClips(mediaPlan.primary)
    }
}

/// Delivery includes sound. A volume adjustment should keep every picture
/// but must never return a previous mix, even on reopening the same project.
struct PreparedMovieKey: Sendable {
    /// Read only the immutable track inventory on the editor actor. A draft
    /// lookup must never open a decoder or send the live composition away.
    struct LoadedAudio: Sendable {
        private(set) var system: Bool
        private(set) var microphone: Bool
        private(set) var external: [AudioClip]

        init(_ media: TimelineCompositionBundle) {
            system = media.systemAudioTrack != nil
            microphone = media.microphoneAudioTrack != nil
            external = media.externalAudio.map(\.clip)
        }

        /// Preview retains muted tracks and applies gain changes in place.
        /// Predict the tracks the exporter will open from the frozen request.
        /// An unavailable optional sound must still be absent from this list.
        func forDelivery(_ request: EditorExportRequest) -> Self {
            var result = self
            result.microphone = microphone && (request.assets.microphone != nil ||
                request.assets.additionalSources.values.contains { $0.microphone != nil })
            result.system = system && request.mediaPlan.sources.contains { id, source in
                source.systemAudioRange != nil && RequiredProjectMedia(project: request.project, sourceID: id).systemAudio
            }
            let available = Dictionary(grouping: external, by: \.id)
            result.external = request.deliveryAudioClips.filter { clip in
                available[clip.id]?.contains { $0.sourcePath == clip.sourcePath } == true
            }
            return result
        }
    }

    let id: String
    let owner: PreparedVideoOwner
    let namespace: PreparedVideoNamespace
    let span: PreparedVideoSpan
    let pictures: [String: PreparedVideoLayout]
    private let mixSignature: Data
    private let versions: Set<EditorMediaFileVersion>

    init?(plan: PreparedVideoPlan, request: EditorExportRequest, audio: LoadedAudio) throws {
        let keys = plan.parts.compactMap(\.key)
        guard request.outputKind == .video, request.outputRange == nil, keys.count == plan.parts.count,
              let owner = keys.first?.owner, keys.allSatisfy({ $0.owner == owner }) else { return nil }
        self.owner = owner
        namespace = plan.namespace
        pictures = Dictionary(uniqueKeysWithValues: keys.map { ($0.id, $0.layout) })
        let project = request.project
        span = try .covering(first: 0, count: plan.frameCount, end: request.mediaPlan.outputDuration,
                             rate: project.exportSettings.frameRate)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var hash = SHA256()
        try hash.append("mix-v1", using: encoder)
        hash.update(data: plan.sourceSignature)
        // Bind file versions to their roles. The same set of files can be
        // assigned to different recordings without changing its membership.
        let digestVersion = plan.namespace.version
        try hash.append([digestVersion(request.assets.source.version),
                         request.assets.microphone.map { digestVersion($0.version) }], using: encoder)
        for (id, source) in request.assets.additionalSources.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            try hash.append(id, using: encoder)
            try hash.append([digestVersion(source.source.version),
                             source.microphone.map { digestVersion($0.version) }], using: encoder)
        }
        try hash.append(pictureTime(request.mediaPlan.outputDuration), using: encoder)
        try hash.append(request.normalizesAudioLoudness, using: encoder)
        try hash.append(ExportEncodingPolicy.audioBitrate, using: encoder)
        try hash.append(project.audio, using: encoder)
        for (id, value) in project.timeline.primarySegmentAudioOverrides.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            try hash.append(id, using: encoder)
            try hash.append(value, using: encoder)
        }
        let clips = request.deliveryAudioClips
        try hash.append(clips, using: encoder)
        // Include the tracks actually loaded. An unavailable optional sound
        // must not freeze a silent fallback into a later successful export.
        try hash.append([audio.system, audio.microphone], using: encoder)
        try hash.append(audio.external, using: encoder)
        if clips.contains(where: \.ducksUnderSpeech) {
            try hash.append(project.timeline.subtitleCues.map(\.timing), using: encoder)
        }
        var files = Set(keys.flatMap(\.versions))
        if let mic = request.assets.microphone { files.insert(mic.version) }
        for source in request.assets.additionalSources.values {
            if let mic = source.microphone { files.insert(mic.version) }
        }
        // Validate all picture assets before publishing, but include only
        // sound sources in the mix digest. A new sticker or a silent HTML
        // overlay must not invalidate a finished soundtrack. Recording and
        // microphone versions are already bound to their roles above.
        for path in Set(clips.map(\.sourcePath)).sorted() {
            try Task.checkCancellation()
            let version = EditorMediaFileVersion(url: ProjectFiles.url(path))
            files.insert(version)
            try hash.append(digestVersion(version), using: encoder)
        }
        versions = files
        mixSignature = Data(hash.finalize())
        id = Self.identifier(mix: mixSignature, pictures: keys.map(\.id))
    }

    private static func identifier(mix: Data, pictures: [String]) -> String {
        var hash = SHA256()
        hash.update(data: mix)
        for id in pictures { hash.update(data: Data(id.utf8)) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Substitute only the recorded picture identities. The stored movie
    /// digest must still match this request's full sound and source identity.
    /// Older indexes and unindexed movies simply miss this optimization.
    func matchesSoundtrack(movieID: String, sections: [String: PreparedVideoLayout]) -> Bool {
        guard !sections.isEmpty, sections.allSatisfy({ $0.key.utf8.count == 64 && $0.value.isValid }) else { return false }
        let ordered = sections.sorted { $0.value.first < $1.value.first }.map(\.key)
        return movieID == Self.identifier(mix: mixSignature, pictures: ordered)
    }

    var isCurrent: Bool {
        PreparedVideoOwner(ProjectFiles.package) == owner && versions.allSatisfy {
            $0.fileNumber != nil && $0.modificationDate != nil &&
                EditorMediaFileVersion(url: URL(fileURLWithPath: $0.standardizedPath)) == $0
        }
    }
}

private extension SHA256 {
    mutating func append(_ value: some Encodable, using encoder: JSONEncoder) throws {
        let data = try encoder.encode(value)
        var length = UInt64(data.count).bigEndian
        withUnsafeBytes(of: &length) { update(bufferPointer: $0) }
        update(data: data)
    }
}
