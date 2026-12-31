import CryptoKit
import Foundation
import RecorderCore

extension ProjectMediaManifest {
    /// Match the playback clock when fingerprinting both the project and
    /// its loaded sources. Leave the saved anchors and undo history intact.
    var preparedVideoManifest: Self {
        guard let camera, !camera.syncAnchors.isEmpty, camera.syncAnchorsForPlayback.isEmpty else { return self }
        var copy = self
        copy.camera?.syncAnchors.removeAll()
        return copy
    }
}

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

    /// Manual WebKit work has its own address. Only an isolated, subtitle-free
    /// insert has a local frame index. Other previews use the full edit key.
    struct Monitor: Codable, Hashable, Sendable {
        let digest: String
        let localFirst: Int?
    }
    var monitor: Monitor?

    // Never do range arithmetic on unchecked offsets from a disk index.
    var isValid: Bool {
        guard OutputFrameRate(rawValue: fps) != nil else { return false }
        if let local = monitor?.localFirst, !(0..<(fps * 86_400)).contains(local) { return false }
        return first >= 0 && first < fps * 86_400 && count > 0 && count <= fps * 11
    }
}

/// The same picture can occur twice in a programme. Keep the presentation
/// address in its public ID, and authenticate the content at the old address
/// before reading an indexed piece from there.
struct PreparedPicture {
    let digest: SHA256.Digest
    private static let hex = Array("0123456789abcdef".utf8)

    func id(at frame: Int) -> String {
        var hash = SHA256()
        hash.update(data: Data(digest))
        var address = UInt64(frame).bigEndian
        withUnsafeBytes(of: &address) { hash.update(bufferPointer: $0) }
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in hash.finalize() {
            bytes.append(Self.hex[Int(byte >> 4)])
            bytes.append(Self.hex[Int(byte & 15)])
        }
        return String(decoding: bytes, as: UTF8.self)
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
    private let recordedShapes: [UUID: Set<CursorAssetID>]
    private let cursorFields: [CursorAssetID: Data]
    private let legacyCatalogs: [(ids: Set<CursorAssetID>, prefix: SHA256)]
    private let map: TimelineMap
    private let pointer: ProjectPointerTrack
    private let recordingMatches: [UUID: NormalizedCrop]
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
        recordingMatches = plan.recordingMatches
        var hash = SHA256()
        try hash.append(["picture-v3", Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
                         Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""],
                        using: encoder)
        try hash.append(namespace.origin ?? namespace.owner, using: encoder)
        var sound = hash
        try hash.append(dimensions, using: encoder)
        shared = hash

        // The catalogue is UI state. Only measurements and colours the cut
        // can draw belong in its cache key. Encode them once per plan.
        var fields: [CursorAssetID: Data] = [:]
        for (id, cursor) in cursors {
            var field = Data()
            try field.appendField(Cursor(name: id.rawValue, hotspot: cursor.hotspot, size: cursor.intrinsicSize,
                                         color: cursor.clickColor, referenceHeight: cursor.scaleReferenceHeight), using: encoder)
            fields[id] = field
        }
        cursorFields = fields

        // Prior builds signed every shape, even ones absent from the edit.
        // Reproduce those exact prefixes for reads only. A missing shape or
        // a changed measurement must never authorize an old picture.
        let systems: Set<CursorAssetID> = [
            .systemArrow, .systemPointingHand, .systemCrosshair, .systemIBeam,
            .systemOpenHand, .systemClosedHand, .systemNotAllowed, .touchDot
        ]
        let rounded = systems.union([.roundedArrow])
        let ink: [CursorIllustrations] = [.orbit, .glove, .puppy, .rabbit, .lantern, .fir, .pencil, .arcade]
        let illustrated = rounded.union(ink.map(\.id))
        legacyCatalogs = [illustrated, rounded, systems].compactMap { ids in
            guard ids.isSubset(of: fields.keys) else { return nil }
            var prefix = hash
            for id in ids.sorted(by: { $0.rawValue < $1.rawValue }) {
                if let field = fields[id] { prefix.update(data: field) }
            }
            return (ids, prefix)
        }

        var recordings: [UUID: Data] = [:]
        var shapes: [UUID: Set<CursorAssetID>] = [:]
        for (id, source) in plan.sources.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            try Task.checkCancellation()
            var picture = SHA256()
            let rendered = source.manifest?.preparedVideoManifest
            var manifest = rendered
            manifest?.microphone = nil
            try picture.append(manifest, using: encoder)
            let visible: [MediaTimeRange?] = [source.videoRange, source.cameraRange]
            try picture.append(visible.map { $0.map { [$0.start, $0.duration] } }, using: encoder)
            if let transition = source.cameraClockTransition {
                try picture.append("camera-clock-v1", using: encoder)
                try picture.append(transition, using: encoder)
            }
            if !source.pointerEvents.isEmpty {
                shapes[id] = Set(source.pointerEvents.lazy.map { $0.cursorAssetID ?? .systemArrow })
            }
            try picture.append(source.pointerEvents, using: encoder)
            recordings[id] = Data(picture.finalize())

            try sound.append(id, using: encoder)
            try sound.append(rendered, using: encoder)
            let audible: [MediaTimeRange?] = [source.videoRange, source.systemAudioRange, source.microphoneRange]
            try sound.append(audible.map { $0.map { [$0.start, $0.duration] } }, using: encoder)
        }
        self.recordings = recordings
        self.recordedShapes = shapes
        for cut in plan.timelineMap.segments {
            try Task.checkCancellation()
            try sound.append([cut.id, cut.sourceID], using: encoder)
            try sound.append([pictureTime(cut.sourceStart), pictureTime(cut.sourceDuration),
                              cut.playbackRate, pictureTime(cut.outputStart)], using: encoder)
            try sound.append(cut.media, using: encoder)
        }
        sourceSignature = Data(sound.finalize())
    }

    // Compare the visible events on this span, including short overlaps
    // needed to ease into and out of a run. An audio-only exception must
    // never invalidate a rendered picture. IDs can change on a razor cut.
    private struct Hint: Encodable {
        let start: Double
        let end: Double
        let activity: KeyboardActivity
    }

    private func visibleHints(in span: PreparedVideoSpan, edits: KeyboardHintEdits?) -> [Hint] {
        let markers = pointer.keyboardWindows(edits: edits)
        let start = span.range.start
        var low = 0, high = markers.count
        while low < high {
            let mid = (low + high) / 2
            if markers[mid].endTime < start - 0.39 { low = mid + 1 } else { high = mid }
        }
        var hints: [Hint] = []
        for marker in markers[low...] {
            if marker.startTime > span.range.end + 0.205 { break }
            hints.append(Hint(start: pictureTime(marker.startTime - start), end: pictureTime(marker.endTime - start),
                              activity: marker.activity))
        }
        return hints
    }

    func picture(span: PreparedVideoSpan, project: RecorderProject, cuts: ArraySlice<ResolvedRecordingSegment>,
                 contextStart: Double, versions: Set<EditorMediaFileVersion>,
                 matches: ((PreparedPicture) -> Bool)? = nil) throws -> PreparedPicture {
        var payload = Data()
        var used = Set<CursorAssetID>()
        let start = span.range.start
        let end = span.range.end + 1
        try payload.appendField(span.frameCount, using: encoder)
        try payload.appendField(pictureTime(span.range.duration), using: encoder)
        // Existing projects keep their original embedded title files. Only
        // invalidate prepared sections that could contain the old framing.
        if versions.contains(where: { TitleSceneAssets.isPortraitPage(($0.standardizedPath as NSString).lastPathComponent) }) {
            try payload.appendField("portrait-framing-v2", using: encoder)
        }
        // Retire prepared pixels from the old cross-recording zoom blend
        // without dropping unrelated sections, single-take projects or audio.
        if zip(cuts, cuts.dropFirst()).contains(where: { a, b in
            a.media == nil && b.media == nil && a.sourceID != b.sourceID
        }) {
            try payload.appendField("recording-cut-v3", using: encoder)
        }
        if project.timeline.showsKeyboardHints == true {
            let hints = visibleHints(in: span, edits: project.timeline.keyboardEdits)
            if !hints.isEmpty {
                try payload.appendField("keyboard-graphite-v3", using: encoder)
                try payload.appendField(project.timeline.keyboardHintStyle ?? KeyboardHintStyle(), using: encoder)
                if hints.contains(where: { $0.activity == .typing }) {
                    try payload.appendField(appLocalized("正在输入"), using: encoder)
                }
                try payload.appendField(hints, using: encoder)
            }
        }
        let opening = project.openingSequence.isEnabled && start < project.openingSequence.duration
        var fixed = opening
        let overrides = project.timeline.zoomClips.compactMap(\.textureOverride)
            + project.timeline.screenMotionClips.compactMap(\.textureOverride)
        let lenses = project.timeline.zoomClips.compactMap(\.lensOverride)
            + project.timeline.screenMotionClips.compactMap(\.lensOverride)
            + project.timeline.screenEffectClips.map(\.lens)
        let looks = [project.motion.lens.texture] + cuts.compactMap { $0.sceneStyle?.motion.lens.texture }
            + overrides.map(\.style) + lenses.map(\.texture)
        // A range flush with either end of the movie omits that feather.
        // Its span-relative timings can be identical after a ripple edit.
        if !project.timeline.screenEffectClips.isEmpty {
            let edges = project.timeline.screenEffectClips.map {
                [$0.timing.startTime <= 0, $0.timing.endTime >= map.outputDuration]
            }
            try payload.appendField(edges, using: encoder)
        }
        if !lenses.isEmpty { try payload.appendField("shot-lens-v1", using: encoder) }
        if looks.contains(where: \.animates) { fixed = true }
        if looks.contains(.crt) { try payload.appendField("crt-geometry-v1", using: encoder) }
        if looks.contains(where: { $0 == .vhs || $0 == .prism || $0 == .macro }) {
            try payload.appendField("screen-texture-v3", using: encoder)
        }
        let followsPointer = project.timeline.zoomClips.contains { $0.origin == .automatic }
            || project.timeline.screenMotionClips.contains { $0.origin == .automatic }
        var sampleCursor = false
        for cut in cuts {
            if let region = recordingMatches[cut.id] {
                try payload.appendField("matched-screen-v1", using: encoder)
                try payload.appendField(region, using: encoder)
            }
            if let recording = recordings[cut.sourceID], cut.media == nil { payload.append(recording) }
            // Automatic camera motion integrates pointer history. For other
            // takes compare the cursor that is actually drawn after smoothing
            // and idle hiding, even across a deleted interval.
            let hasPointer = cut.media == nil && recordedShapes[cut.sourceID] != nil
            let style = cut.sceneStyle?.cursor ?? project.cursorStyle
            let visible = hasPointer && !pointer.hidesCursor(throughout: span.range, style: style)
            if visible, cut.outputStart < span.range.end, cut.outputEnd > start {
                if style.assetID == .automatic || style.assetID.isIllustrated {
                    for role in recordedShapes[cut.sourceID] ?? [] {
                        used.insert(style.assetID.resolving(recorded: role))
                    }
                } else {
                    used.insert(style.assetID)
                }
            }
            let needsWholeTake = followsPointer && hasPointer
            if visible && !needsWholeTake { sampleCursor = true }
            let lower = needsWholeTake ? cut.outputStart : max(cut.outputStart, contextStart)
            let upper = needsWholeTake ? cut.outputEnd : min(cut.outputEnd, end)
            let source = cut.sourceStart + (lower - cut.outputStart) * cut.playbackRate
            try payload.appendField(cut.sourceID, using: encoder)
            try payload.appendField([pictureTime(lower - start), pictureTime(upper - start),
                             pictureTime(source), cut.playbackRate], using: encoder)
            try payload.appendField(cut.media, using: encoder)
            try payload.appendField(cut.sceneStyle, using: encoder)
            try payload.appendField(cut.crop, using: encoder)
            if let rotation = cut.mediaRotation {
                try payload.appendField(rotation, using: encoder)
            }
            if (cut.sceneStyle?.canvas ?? project.canvas).backgroundSource.usesProgrammeClock { fixed = true }
        }
        if project.motion.lens.mode != .classic || lenses.contains(where: { $0.mode != .classic }) ||
            cuts.contains(where: { ($0.sceneStyle?.motion.lens.mode ?? .classic) != .classic }) {
            if followsPointer { try payload.appendField("fixed-hold-v3", using: encoder) }
        }
        if !project.timeline.screenMotionClips.isEmpty {
            try payload.appendField("screen-optics-v4", using: encoder)
        }
        if project.motion.lens.usesDiagonalFocus || lenses.contains(where: { $0.usesDiagonalFocus }) || cuts.contains(where: { $0.sceneStyle?.motion.lens.usesDiagonalFocus == true }) {
            let crossesSources = cuts.contains { $0.sourceID != cuts.first?.sourceID }
            try payload.appendField(crossesSources ? "canvas-depth-v6" : "canvas-depth-v5", using: encoder)
        }
        if !used.isEmpty { try payload.appendField("cursor-exposure-v1", using: encoder) }
        if used.contains(where: { $0.rawValue.hasPrefix("dogsc.role.") }) {
            try payload.appendField("cursor-role-outline-v2", using: encoder)
        }
        if !followsPointer {
            let samples = sampleCursor ? try visibleCursor(span, project: project) : Data()
            payload.append(Data(SHA256.hash(data: samples)))
        }
        // A moving background is sampled on the programme clock, even
        // when all other content moved exactly with the source recording.
        if fixed { try payload.appendField(span.firstFrame, using: encoder) }
        var local = project
        local.timeline.keyboardEdits = nil
        local.timeline.showsKeyboardHints = nil
        local.timeline.keyboardHintStyle = nil
        let boundaries = local.timeline.makeRelative(to: span, fps: project.exportSettings.frameRate.rawValue)
        try payload.appendField(boundaries, using: encoder)
        try payload.appendField(local, using: encoder)
        try payload.appendField(versions.map(namespace.version).sorted { $0.standardizedPath < $1.standardizedPath }, using: encoder)
        func finish(_ prefix: SHA256) -> PreparedPicture {
            var hash = prefix
            hash.update(data: payload)
            return PreparedPicture(digest: hash.finalize())
        }
        var prefix = shared
        // Retired and unknown cursor IDs fall back to the system arrow.
        if used.contains(where: { cursorFields[$0] == nil }) { used.insert(.systemArrow) }
        for id in used.sorted(by: { $0.rawValue < $1.rawValue }) {
            if let field = cursorFields[id] { prefix.update(data: field) }
        }
        let current = finish(prefix)
        guard !legacyCatalogs.isEmpty, let matches, !matches(current) else { return current }
        for legacy in legacyCatalogs where used.isSubset(of: legacy.ids) && used != legacy.ids {
            let prior = finish(legacy.prefix)
            if matches(prior) { return prior }
        }
        return current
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
                           pictureTime(sample.velocity.x), pictureTime(sample.velocity.y),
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
        screenEffectClips = screenEffectClips.map { clip in
            var local = clip
            local.timing = shiftedTiming(clip.timing)
            return local
        }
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
        private(set) var interaction: [InteractionSoundPlan.Cue]

        init(_ media: TimelineCompositionBundle) {
            system = media.hasSystemAudio
            microphone = media.hasMicrophoneAudio
            external = media.externalAudio.map(\.clip)
            interaction = media.interactionSource?.cues ?? []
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
        // Adjacent cuts now change gain in the silent space between
        // occurrences. Keep earlier single-take and insert-only mixes valid.
        let recordingCuts = (audio.system || audio.microphone) &&
            request.mediaPlan.primary.slices.lazy.filter { $0.media == nil }.prefix(2).count > 1
        let revisedMix = !project.timeline.primarySegmentAudioOverrides.isEmpty ||
            request.mediaPlan.primary.slices.contains { abs($0.sourceTimeScale - 1) > 0.000_001 }
        try hash.append(recordingCuts ? "mix-v3" : (revisedMix ? "mix-v2" : "mix-v1"), using: encoder)
        // Keep prepared pictures and unrelated delivery mixes addressable.
        if request.normalizesAudioLoudness && (audio.system || audio.external.contains(where: {
            $0.videoOrigin?.isRecordingSound == true && $0.videoOrigin?.microphone == false
        })) {
            try hash.append("recording-levels-v1", using: encoder)
        }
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
        if !audio.interaction.isEmpty {
            try hash.append("interaction-banks-v3", using: encoder)
            try hash.append(audio.interaction, using: encoder)
        }
        if clips.contains(where: \.ducksUnderSpeech) {
            try hash.append(project.timeline.speechForDucking, using: encoder)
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

private extension Data {
    /// Same length-prefixed representation as SHA256.append. A compatibility
    /// lookup reuses the encoded fields and pointer samples of the first pass.
    mutating func appendField(_ value: some Encodable, using encoder: JSONEncoder) throws {
        let data = try encoder.encode(value)
        var length = UInt64(data.count).bigEndian
        Swift.withUnsafeBytes(of: &length) { append(contentsOf: $0) }
        append(data)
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
