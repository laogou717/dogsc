import Foundation

public struct InsertedMedia: Codable, Equatable, Sendable {
    public var path: String
    public enum StillRole: String, Codable, Sendable { case freeze, overlayTail }
    public var stillRole: StillRole?
    public internal(set) var markerOriginID: UUID?
    public var editableDuration: TimeInterval { stillRole == nil ? fileDuration : .greatestFiniteMagnitude }
    public var fileDuration: TimeInterval
    public var name: String
    public var usesFrameStyle: Bool
    public var screenAppearance: ScreenCardAppearance?
    public var sourceAspectRatio: Double?
    public var cameraSlot: MotionCameraSlot?
    public var motionPath: String?
    public var imagePath: String?
    public var properties: [String: AnimationPropertyValue]
    public var soundPath: String?
    public var elementEdits: [String: MotionElementEdit] = [:]
    public var overlayOrigin: TransferableVisualClip? = nil
    public var transferSound: VisualClipSound? = nil

    public var isImportedVideo: Bool {
        imagePath == nil && motionPath == nil && stillRole == nil
    }

    public var hasEmbeddedAudio: Bool {
        guard imagePath == nil, stillRole == nil else { return false }
        if transferSound != nil || soundPath != nil { return true }
        return motionPath == nil
    }

    public init(path: String, fileDuration: TimeInterval, name: String, usesFrameStyle: Bool = false,
                motionPath: String? = nil, properties: [String: AnimationPropertyValue] = [:], soundPath: String? = nil,
                screenAppearance: ScreenCardAppearance? = ScreenCardAppearance(), sourceAspectRatio: Double? = nil,
                imagePath: String? = nil) {
        self.path = path
        self.fileDuration = fileDuration
        self.name = name
        self.usesFrameStyle = usesFrameStyle
        self.screenAppearance = screenAppearance
        self.sourceAspectRatio = sourceAspectRatio.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.motionPath = motionPath
        self.imagePath = imagePath
        self.properties = properties
        self.soundPath = soundPath
    }

    private enum CodingKeys: String, CodingKey { case stillRole, markerOriginID, cameraSlot, path, fileDuration, name, usesFrameStyle, motionPath, imagePath, properties, soundPath, elementEdits, screenAppearance, sourceAspectRatio, overlayOrigin, transferSound }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        stillRole = try c.decodeIfPresent(StillRole.self, forKey: .stillRole)
        markerOriginID = try c.decodeIfPresent(UUID.self, forKey: .markerOriginID)
        fileDuration = try c.decode(TimeInterval.self, forKey: .fileDuration)
        name = try c.decode(String.self, forKey: .name)
        usesFrameStyle = try c.decodeIfPresent(Bool.self, forKey: .usesFrameStyle) ?? false
        screenAppearance = try c.decodeIfPresent(ScreenCardAppearance.self, forKey: .screenAppearance)
        sourceAspectRatio = try c.decodeIfPresent(Double.self, forKey: .sourceAspectRatio).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        cameraSlot = try c.decodeIfPresent(MotionCameraSlot.self, forKey: .cameraSlot)
        motionPath = try c.decodeIfPresent(String.self, forKey: .motionPath)
        imagePath = try c.decodeIfPresent(String.self, forKey: .imagePath)
        properties = try c.decodeIfPresent([String: AnimationPropertyValue].self, forKey: .properties) ?? [:]
        soundPath = try c.decodeIfPresent(String.self, forKey: .soundPath)
        elementEdits = try c.decodeIfPresent([String: MotionElementEdit].self, forKey: .elementEdits) ?? [:]
        overlayOrigin = try c.decodeIfPresent(TransferableVisualClip.self, forKey: .overlayOrigin)
        transferSound = try c.decodeIfPresent(VisualClipSound.self, forKey: .transferSound)
    }
}

public struct RecordingSegment: Codable, Equatable, Identifiable, Sendable {
    public static let minimumPlaybackRate: Double = 1
    public static let maximumPlaybackRate: Double = 100

    public var id: UUID
    public var sourceStart: TimeInterval
    public var sourceDuration: TimeInterval
    public var playbackRate: Double
    public var media: InsertedMedia?
    public var sourceID: UUID?
    public var sceneStyle: SegmentSceneStyle?
    public var crop: NormalizedCrop?

    public var resolvedSourceID: UUID {
        media == nil ? (sourceID ?? RecordingSource.primaryID) : RecordingSource.primaryID
    }

    public init(
        id: UUID = UUID(),
        sourceStart: TimeInterval,
        sourceDuration: TimeInterval,
        playbackRate: Double = 1,
        media: InsertedMedia? = nil,
        sourceID: UUID? = nil,
        sceneStyle: SegmentSceneStyle? = nil,
        crop: NormalizedCrop? = nil
    ) {
        self.id = id
        self.sourceStart = sourceStart
        self.sourceDuration = sourceDuration
        self.playbackRate = playbackRate.isFinite && playbackRate > 0
            ? playbackRate : 1
        self.media = media
        self.sourceID = sourceID
        self.sceneStyle = sceneStyle
        self.crop = crop?.clamped()
    }

    public var sourceEnd: TimeInterval {
        sourceStart + sourceDuration
    }

    public var outputDuration: TimeInterval {
        sourceDuration / playbackRate
    }

    private enum CodingKeys: String, CodingKey {
        case id, sourceStart, sourceDuration, playbackRate, media, sourceID, sceneStyle, crop
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(UUID.self, forKey: .id),
            sourceStart: try container.decode(TimeInterval.self, forKey: .sourceStart),
            sourceDuration: try container.decode(TimeInterval.self, forKey: .sourceDuration),
            playbackRate: try container.decodeIfPresent(Double.self, forKey: .playbackRate) ?? 1,
            media: try container.decodeIfPresent(InsertedMedia.self, forKey: .media),
            sourceID: try container.decodeIfPresent(UUID.self, forKey: .sourceID),
            sceneStyle: try container.decodeIfPresent(SegmentSceneStyle.self, forKey: .sceneStyle),
            crop: try container.decodeIfPresent(NormalizedCrop.self, forKey: .crop)
        )
    }
}

public enum SourceSequence: Codable, Equatable, Sendable {
    case fullRecording
    case edited([RecordingSegment])

    private enum Kind: String, Codable {
        case fullRecording
        case edited
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case segments
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .fullRecording:
            self = .fullRecording
        case .edited:
            self = .edited(
                try container.decode([RecordingSegment].self, forKey: .segments)
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .fullRecording:
            try container.encode(Kind.fullRecording, forKey: .kind)
        case let .edited(segments):
            try container.encode(Kind.edited, forKey: .kind)
            try container.encode(segments, forKey: .segments)
        }
    }
}

public struct TransitionTiming: Codable, Equatable, Sendable {
    public var startTime: TimeInterval
    public var duration: TimeInterval
    public var leadInDuration: TimeInterval
    public var leadInProgressOffset: Double
    public var easing: ZoomEasingPreset
    public var customCurve: ZoomBezierCurve
    public var returnDuration: TimeInterval
    public var returnProgressOffset: Double
    public var preferredLeadInDuration: TimeInterval?
    public var preferredReturnDuration: TimeInterval?

    public var requestedLeadInDuration: TimeInterval { preferredLeadInDuration ?? leadInDuration }

    public func requestedReturnDuration(defaultTransition: TimeInterval = 0.7) -> TimeInterval {
        preferredReturnDuration ?? (returnDuration > 0.000_1 ? returnDuration : max(defaultTransition, 0))
    }

    public mutating func preserveTransitionIntent(defaultTransition: TimeInterval = 0.7) {
        if preferredLeadInDuration == nil { preferredLeadInDuration = leadInDuration }
        if preferredReturnDuration == nil {
            preferredReturnDuration = requestedReturnDuration(defaultTransition: defaultTransition)
        }
    }

    public init(
        startTime: TimeInterval,
        duration: TimeInterval = 0.7,
        leadInDuration: TimeInterval? = nil,
        easing: ZoomEasingPreset = .cubic,
        customCurve: ZoomBezierCurve = .cubic,
        returnDuration: TimeInterval = 0,
        leadInProgressOffset: Double = 0,
        returnProgressOffset: Double = 0,
        preferredLeadInDuration: TimeInterval? = nil,
        preferredReturnDuration: TimeInterval? = nil
    ) {
        self.startTime = startTime
        self.duration = duration
        self.leadInDuration = min(max(leadInDuration ?? duration, 0), 5)
        self.leadInProgressOffset = min(max(leadInProgressOffset, 0), 1)
        self.easing = easing
        self.customCurve = customCurve
        self.returnDuration = min(max(returnDuration, 0), 5)
        self.returnProgressOffset = min(max(returnProgressOffset, 0), 1)
        self.preferredLeadInDuration = preferredLeadInDuration
        self.preferredReturnDuration = preferredReturnDuration
    }

    public var endTime: TimeInterval {
        startTime + duration
    }

    public var leadInEndTime: TimeInterval {
        startTime + min(leadInDuration, duration)
    }

    public var effectEndTime: TimeInterval {
        endTime + returnDuration
    }

    private enum CodingKeys: String, CodingKey {
        case startTime, duration, leadInDuration, leadInProgressOffset
        case easing, customCurve, returnDuration, returnProgressOffset
        case preferredLeadInDuration, preferredReturnDuration
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        startTime = try container.decode(TimeInterval.self, forKey: .startTime)
        duration = try container.decode(TimeInterval.self, forKey: .duration)
        leadInDuration = min(
            max(try container.decodeIfPresent(TimeInterval.self, forKey: .leadInDuration) ?? 0.55, 0),
            5
        )
        leadInProgressOffset = min(
            max(try container.decodeIfPresent(Double.self, forKey: .leadInProgressOffset) ?? 0, 0),
            1
        )
        easing = try container.decodeIfPresent(ZoomEasingPreset.self, forKey: .easing) ?? .cubic
        customCurve = try container.decodeIfPresent(ZoomBezierCurve.self, forKey: .customCurve) ?? .cubic
        returnDuration = min(
            max(try container.decodeIfPresent(TimeInterval.self, forKey: .returnDuration) ?? 0, 0),
            5
        )
        preferredLeadInDuration = try container.decodeIfPresent(TimeInterval.self, forKey: .preferredLeadInDuration)
        preferredReturnDuration = try container.decodeIfPresent(TimeInterval.self, forKey: .preferredReturnDuration)
        returnProgressOffset = min(
            max(try container.decodeIfPresent(Double.self, forKey: .returnProgressOffset) ?? 0, 0),
            1
        )
    }
}

public struct PrimarySegmentAudioOverrides: Codable, Equatable, Sendable {
    public var videoAudio: VideoAudioAttachment?
    public var systemVolume: Double?
    public var microphoneVolume: Double?
    public var isSystemMuted: Bool?
    public var isMicrophoneMuted: Bool?

    public init(
        systemVolume: Double? = nil,
        microphoneVolume: Double? = nil,
        isSystemMuted: Bool? = nil,
        isMicrophoneMuted: Bool? = nil
    ) {
        self.systemVolume = systemVolume.map { min(max($0, 0), 1) }
        self.microphoneVolume = microphoneVolume.map { min(max($0, 0), 1) }
        self.isSystemMuted = isSystemMuted
        self.isMicrophoneMuted = isMicrophoneMuted
    }

    public var inheritsMix: Bool {
        systemVolume == nil
            && microphoneVolume == nil
            && isSystemMuted == nil
            && isMicrophoneMuted == nil
    }

    public var isEmpty: Bool { videoAudio == nil && inheritsMix }
}

public struct ProjectTimeline: Codable, Equatable, Sendable {
    public var sourceSequence: SourceSequence {
        didSet { segmentOutputEnds = Self.outputEnds(for: sourceSequence) }
    }

    private(set) var segmentOutputEnds: [TimeInterval]

    private static func outputEnds(for sequence: SourceSequence) -> [TimeInterval] {
        guard case let .edited(segments) = sequence else { return [] }
        var ends: [TimeInterval] = []
        ends.reserveCapacity(segments.count)
        var end: TimeInterval = 0
        for index in segments.indices {
            let duration = segments[index].outputDuration
            end += duration
            guard duration >= 0, end.isFinite else { return [] }
            ends.append(end)
        }
        return ends
    }
    public var primarySegmentAudioOverrides: [UUID: PrimarySegmentAudioOverrides]
    public var zoomClips: [ZoomAnimationClip]
    public var screenMotionClips: [ScreenMotionClip]
    public var shotCreationLens: RecordingLens?
    public var cameraMotionClips: [CameraMotionClip]
    private var storedScreenEffects: [ScreenEffectClip]?
    public var screenEffectClips: [ScreenEffectClip] {
        get { storedScreenEffects ?? [] }
        set { storedScreenEffects = newValue.isEmpty ? nil : newValue }
    }
    public var mosaicClips: [MosaicClip]
    public var stickerClips: [StickerClip]
    public var animationClips: [AnimationClip]
    public var audioClips: [AudioClip]
    public var videoClips: [VideoClip] {
        didSet { videoJoinStarts = Self.videoJoinStarts(for: videoClips) }
    }
    private var videoJoinStarts: [UUID: TimeInterval]

    private static func videoJoinStarts(for clips: [VideoClip]) -> [UUID: TimeInterval] {
        guard clips.count > 1 else { return [:] }
        var starts: [UUID: TimeInterval] = [:]
        let layers = Dictionary(grouping: clips.filter { $0.opacity > 0 && $0.timing.duration > 0 }, by: \.layerIndex)
        for layer in layers.values {
            var coveredUntil = -Double.infinity
            for clip in layer.sorted(by: { $0.timing.startTime < $1.timing.startTime }) {
                let gap = clip.timing.startTime - coveredUntil
                if gap > 0, gap <= 0.001 { starts[clip.id] = coveredUntil }
                coveredUntil = max(coveredUntil, clip.timing.endTime)
            }
        }
        return starts
    }

    func videoPresentationStart(_ clip: VideoClip) -> TimeInterval {
        videoJoinStarts[clip.id] ?? clip.timing.startTime
    }

    public func presentsVideo(_ clip: VideoClip, at time: TimeInterval) -> Bool {
        clip.opacity > 0 && time >= videoPresentationStart(clip) && time < clip.timing.endTime
    }
    public var subtitleCues: [SubtitleCue] {
        didSet { subtitleCuesAreSorted = Self.areSortedNonOverlapping(subtitleCues) }
    }
    public private(set) var subtitleCuesAreSorted: Bool
    public var subtitleStyle: SubtitleStyle
    public var showsKeyboardHints: Bool?
    public var keyboardHintStyle: KeyboardHintStyle?
    public var keyboardEdits: KeyboardHintEdits?

    private static func areSortedNonOverlapping(_ cues: [SubtitleCue]) -> Bool {
        guard cues.count > 1 else { return true }
        var previousEnd = cues[0].timing.endTime
        for index in 1..<cues.count {
            let timing = cues[index].timing
            if timing.startTime < previousEnd - 1e-6 || timing.startTime < cues[index - 1].timing.startTime {
                return false
            }
            previousEnd = timing.endTime
        }
        return true
    }
    public var mediaAssets: [MediaAsset]
    public var mediaFolders = MediaFolderIndex()

    public init(
        sourceSequence: SourceSequence = .fullRecording,
        primarySegmentAudioOverrides: [UUID: PrimarySegmentAudioOverrides] = [:],
        zoomClips: [ZoomAnimationClip] = [],
        screenMotionClips: [ScreenMotionClip] = [],
        cameraMotionClips: [CameraMotionClip] = [],
        screenEffectClips: [ScreenEffectClip] = [],
        mosaicClips: [MosaicClip] = [],
        stickerClips: [StickerClip] = [],
        animationClips: [AnimationClip] = [],
        audioClips: [AudioClip] = [],
        videoClips: [VideoClip] = [],
        subtitleCues: [SubtitleCue] = [],
        subtitleStyle: SubtitleStyle = SubtitleStyle(),
        mediaAssets: [MediaAsset] = []
    ) {
        self.sourceSequence = sourceSequence
        segmentOutputEnds = Self.outputEnds(for: sourceSequence)
        self.primarySegmentAudioOverrides = primarySegmentAudioOverrides
        self.zoomClips = zoomClips
        self.screenMotionClips = screenMotionClips
        self.cameraMotionClips = cameraMotionClips
        storedScreenEffects = screenEffectClips.isEmpty ? nil : screenEffectClips
        self.mosaicClips = mosaicClips
        self.stickerClips = stickerClips
        self.animationClips = animationClips
        self.audioClips = audioClips
        self.videoClips = videoClips
        videoJoinStarts = Self.videoJoinStarts(for: videoClips)
        self.subtitleCues = subtitleCues
        subtitleCuesAreSorted = Self.areSortedNonOverlapping(subtitleCues)
        self.subtitleStyle = subtitleStyle
        self.mediaAssets = mediaAssets
    }

    private enum CodingKeys: String, CodingKey {
        case sourceSequence
        case primarySegmentAudioOverrides
        case zoomClips
        case screenMotionClips
        case shotCreationLens
        case cameraMotionClips
        case storedScreenEffects = "screenEffectClips"
        case mosaicClips
        case stickerClips
        case animationClips
        case audioClips
        case videoClips
        case subtitleCues
        case subtitleStyle, showsKeyboardHints, keyboardHintStyle, keyboardEdits
        case mediaAssets, mediaFolders
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sourceSequence = try container.decodeIfPresent(
            SourceSequence.self,
            forKey: .sourceSequence
        ) ?? .fullRecording
        segmentOutputEnds = Self.outputEnds(for: sourceSequence)
        showsKeyboardHints = try container.decodeIfPresent(Bool.self, forKey: .showsKeyboardHints)
        keyboardHintStyle = try container.decodeIfPresent(KeyboardHintStyle.self, forKey: .keyboardHintStyle)?.normalized
        keyboardEdits = try container.decodeIfPresent(KeyboardHintEdits.self, forKey: .keyboardEdits)
        primarySegmentAudioOverrides = try container.decodeIfPresent(
            [UUID: PrimarySegmentAudioOverrides].self,
            forKey: .primarySegmentAudioOverrides
        ) ?? [:]
        zoomClips = try container.decodeIfPresent(
            [ZoomAnimationClip].self,
            forKey: .zoomClips
        ) ?? []
        screenMotionClips = try container.decodeIfPresent(
            [ScreenMotionClip].self,
            forKey: .screenMotionClips
        ) ?? []
        shotCreationLens = try container.decodeIfPresent(RecordingLens.self, forKey: .shotCreationLens)
        cameraMotionClips = try container.decodeIfPresent(
            [CameraMotionClip].self,
            forKey: .cameraMotionClips
        ) ?? []
        let effects = try container.decodeIfPresent([ScreenEffectClip].self, forKey: .storedScreenEffects)
        storedScreenEffects = effects?.isEmpty == false ? effects : nil
        mosaicClips = try container.decodeIfPresent(
            [MosaicClip].self,
            forKey: .mosaicClips
        ) ?? []
        stickerClips = try container.decodeIfPresent(
            [StickerClip].self,
            forKey: .stickerClips
        ) ?? []
        animationClips = try container.decodeIfPresent(
            [AnimationClip].self,
            forKey: .animationClips
        ) ?? []
        audioClips = try container.decodeIfPresent([AudioClip].self, forKey: .audioClips) ?? []
        videoClips = try container.decodeIfPresent([VideoClip].self, forKey: .videoClips) ?? []
        videoJoinStarts = Self.videoJoinStarts(for: videoClips)
        subtitleCues = try container.decodeIfPresent([SubtitleCue].self, forKey: .subtitleCues) ?? []
        subtitleCuesAreSorted = Self.areSortedNonOverlapping(subtitleCues)
        subtitleStyle = try container.decodeIfPresent(SubtitleStyle.self, forKey: .subtitleStyle) ?? SubtitleStyle()
        mediaFolders = try container.decodeIfPresent(MediaFolderIndex.self, forKey: .mediaFolders) ?? MediaFolderIndex()
        mediaAssets = try container.decodeIfPresent([MediaAsset].self, forKey: .mediaAssets) ?? []
    }
}

public extension ProjectTimeline {
    func insertedMedia(atOutputTime time: TimeInterval) -> InsertedMedia? {
        insertedPlayback(atOutputTime: time)?.media
    }

    func insertedPlayback(atOutputTime time: TimeInterval) -> (media: InsertedMedia, localTime: TimeInterval, playbackRate: Double)? {
        recordingSegmentBoundary(atOutputTime: time).insertedPlayback(at: time)
    }

    func associatedEffectAudioClips(overlappingStart start: TimeInterval, end: TimeInterval) -> [AudioClip] {
        guard start.isFinite, end.isFinite, end > start else { return [] }
        let maxShortDuration = max((end - start) * 3, 15)
        return audioClips.filter { clip in
            let overlap = min(clip.timing.endTime, end) - max(clip.timing.startTime, start)
            guard clip.videoOrigin == nil, overlap > 0.02 else { return false }
            return clip.kind == .effect || clip.timing.duration <= maxShortDuration
        }
    }
}

public extension ProjectTimeline {
    mutating func resetSegmentAudioMix(_ id: UUID) {
        var inherited = PrimarySegmentAudioOverrides()
        inherited.videoAudio = primarySegmentAudioOverrides[id]?.videoAudio
        primarySegmentAudioOverrides[id] = inherited.isEmpty ? nil : inherited
    }
}
