import Foundation
import RecorderCore

/// A reusable scene configuration. Media, cuts, timed animations and recording
/// clock corrections stay with the project; all static presentation defaults
/// travel together, including crop and camera visibility.
struct EditorStylePreset: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var name: String
    var canvas: CanvasStyle
    var camera: CameraStyle
    var motion: MotionStyle
    var cursor: CursorStyle
    var includesBackground: Bool
    // Optional additions distinguish old, deliberately partial presets from
    // complete snapshots. Missing fields must not overwrite the target.
    var formatVersion: Int?
    var sourceDimensions: CanvasDimensions?
    var audio: AudioStyle?
    var showsKeyboardHints: Bool?
    var keyboardHintStyle: KeyboardHintStyle?
    var opening: OpeningSequence?
    var backgroundAsset: ScenePresetBackgroundAsset?

    var includesCrop: Bool { (formatVersion ?? 1) >= 2 }

    init(
        id: UUID = UUID(),
        name: String,
        project: RecorderProject,
        sourceDimensions: CanvasDimensions? = nil,
        zoomCreationScale: Double? = nil
    ) {
        self.id = id
        self.name = name
        canvas = project.canvas
        camera = project.camera
        motion = project.motion
        motion.defaultZoomScale = project.motion.defaultZoomScale ?? zoomCreationScale
        cursor = project.cursorStyle
        audio = project.audio
        showsKeyboardHints = project.timeline.showsKeyboardHints
        keyboardHintStyle = project.timeline.keyboardHintStyle
        opening = project.openingSequence
        formatVersion = 4
        self.sourceDimensions = sourceDimensions
        switch canvas.backgroundSource {
        case .projectImage, .projectVideo: includesBackground = false
        default: includesBackground = true
        }
    }

    /// `backgroundOverride` is a project-owned copy made before committing the
    /// command. Callers surface unavailable resources; no broken path is applied.
    func applying(
        to baseline: RecorderProject,
        backgroundOverride: BackgroundSource? = nil
    ) -> RecorderProject {
        var result = baseline
        var appliedCanvas = canvas
        if !includesCrop { appliedCanvas.crop = baseline.canvas.crop }
        if let backgroundOverride {
            appliedCanvas.backgroundSource = backgroundOverride
        } else if !includesBackground || backgroundAsset != nil
                    || !backgroundIsAvailable(appliedCanvas.backgroundSource) {
            appliedCanvas.backgroundSource = baseline.canvas.backgroundSource
        }
        result.canvas = appliedCanvas
        result.camera = camera
        if !includesCrop { result.camera.isHidden = baseline.camera.isHidden }
        result.motion = motion
        if motion.defaultZoomScale == nil {
            result.motion.defaultZoomScale = baseline.motion.defaultZoomScale
        }
        result.cursorStyle = cursor
        if let audio { result.audio = audio }
        applyKeyboardSettings(to: &result.timeline)
        if let opening { result.openingSequence = opening }
        return result
    }

    /// One output canvas for the programme. Per-occurrence styling cannot
    /// change its ratio, even when the programme has only a single clip.
    func applying(to baseline: RecorderProject, segments: [ResolvedRecordingSegment],
                  selected ids: Set<UUID>, backgroundOverride: BackgroundSource? = nil) -> RecorderProject {
        guard !ids.isEmpty else { return baseline }
        // Use authored values, including implicit source IDs and unrounded
        // edit boundaries. The map is only needed to materialize an uncut take.
        let clips: [RecordingSegment]
        switch baseline.timeline.sourceSequence {
        case let .edited(authored):
            clips = authored
        case .fullRecording:
            guard segments.count == 1, let take = segments.first else { return baseline }
            clips = [RecordingSegment(id: take.id, sourceStart: take.sourceStart, sourceDuration: take.sourceDuration)]
        }
        guard ids.isSubset(of: Set(clips.map(\.id))) else { return baseline }
        var result = baseline
        result.canvas.aspectRatio = canvas.aspectRatio
        result.canvas.customAspectRatio = canvas.customAspectRatio

        let unselectedSources = Set(clips.lazy.filter { $0.media == nil && !ids.contains($0.id) }.map(\.resolvedSourceID))
        let crop = canvas.crop.clamped()
        var updatedSources = Set<UUID>()
        let usesCrop = includesCrop
        let authored = clips.map { original -> RecordingSegment in
            guard ids.contains(original.id) else { return original }
            var clip = original
            let local = baseline.sceneProject(for: clip)
            let applied = applying(to: local, backgroundOverride: backgroundOverride)
            clip.sceneStyle = SegmentSceneStyle(project: applied, presetID: id, presetName: name)
            clip.media?.usesFrameStyle = true
            guard usesCrop, clip.media?.imagePath == nil, clip.media?.motionPath == nil else { return clip }
            // Shared recording crops must not change unselected siblings.
            // Inserted videos and individually framed clips own their crop.
            if clip.media != nil || unselectedSources.contains(clip.resolvedSourceID) {
                if local.canvas.crop != crop || clip.crop != nil { clip.crop = crop }
            } else {
                if updatedSources.insert(clip.resolvedSourceID).inserted {
                    result.setCrop(crop, for: clip.resolvedSourceID)
                }
                if clip.crop != nil { clip.crop = crop }
            }
            return clip
        }
        result.timeline.sourceSequence = .edited(authored)
        // Interaction sounds and key visibility belong to the programme.
        // A partial look must not change other clips or the live mix. Even
        // a full application keeps recorded events and their individual edits.
        if ids.count == clips.count {
            applyKeyboardSettings(to: &result.timeline)
            if let audio, (formatVersion ?? 1) >= 3 {
                result.audio.motionSounds = audio.motionSounds
                result.audio.clickSounds = audio.clickSounds
                result.audio.typingSounds = audio.typingSounds
                result.audio.soundMix = audio.soundMix
            }
        }
        return result
    }

    private func applyKeyboardSettings(to timeline: inout ProjectTimeline) {
        if let showsKeyboardHints { timeline.showsKeyboardHints = showsKeyboardHints }
        if (formatVersion ?? 1) >= 4 { timeline.keyboardHintStyle = keyboardHintStyle }
    }

    func matchesConfiguration(of project: RecorderProject, zoomCreationScale: Double? = nil) -> Bool {
        let current = EditorStylePreset(name: name, project: project, zoomCreationScale: zoomCreationScale)
        return canvas == current.canvas && camera == current.camera
            && motion == current.motion && cursor == current.cursor
            && audio == current.audio && opening == current.opening
            && showsKeyboardHints == current.showsKeyboardHints
            && (keyboardHintStyle ?? .init()) == (current.keyboardHintStyle ?? .init())
    }

    var hasAvailableBackground: Bool {
        if let backgroundAsset { return backgroundAsset.isAvailable }
        return includesBackground && backgroundIsAvailable(canvas.backgroundSource)
    }

    private func backgroundIsAvailable(_ source: BackgroundSource) -> Bool {
        switch source {
        case let .systemImage(path), let .systemVideo(path):
            return FileManager.default.fileExists(atPath: path)
        case .projectImage, .projectVideo: return false
        case .pattern, .dynamicFlow: return true
        }
    }
}

@MainActor
enum EditorStylePresetStore {
    // Keep the existing key so the user's presets survive the coverage upgrade.
    private static let key = "editor-style-presets-v1"
    private static let defaultIDKey = "editor-scene-preset.default-id"
    private static let cropIDKey = "editor-scene-preset.use-crop-id"
    private static var defaults: UserDefaults {
        UserDefaults(suiteName: "cn.laogou.dogsc") ?? .standard
    }

    static func load() -> [EditorStylePreset] {
        guard let data = defaults.data(forKey: key),
              let presets = try? JSONDecoder().decode([EditorStylePreset].self, from: data)
        else { return [] }
        return presets
    }

    static func save(_ presets: [EditorStylePreset]) throws {
        defaults.set(try JSONEncoder().encode(presets), forKey: key)
    }

    static var defaultPresetID: UUID? {
        get { defaults.string(forKey: defaultIDKey).flatMap(UUID.init(uuidString:)) }
        set {
            if newValue != defaultPresetID { defaults.removeObject(forKey: cropIDKey) }
            defaults.set(newValue?.uuidString, forKey: defaultIDKey)
        }
    }

    static var usesDefaultCrop: Bool {
        get {
            guard let id = defaultPresetID else { return false }
            return defaults.string(forKey: cropIDKey) == id.uuidString
        }
        set { defaults.set(newValue ? defaultPresetID?.uuidString : nil, forKey: cropIDKey) }
    }

    static var selectedPreset: EditorStylePreset? {
        defaultPresetID.flatMap { id in load().first { $0.id == id } }
    }

    /// The only cursor property carried across recordings is an explicit theme choice.
    static func newRecording(capture: CaptureConfiguration) -> RecorderProject {
        let selected = selectedPreset
        return newRecording(capture: capture, preset: selected, useCrop: usesDefaultCrop,
                            desktop: selected?.hasAvailableBackground == true ? nil : SystemWallpaperLibrary.currentBackgroundSource(),
                            cursorTheme: AppPreferences.rememberedCursorTheme())
    }

    static func newRecording(capture: CaptureConfiguration, preset: EditorStylePreset?,
                             useCrop: Bool, desktop: BackgroundSource?, cursorTheme: CursorAssetID? = nil) -> RecorderProject {
        var fresh = RecorderProject(capture: capture, exportSettings: RecordingDefaults().exportSettings)
        if let desktop { fresh.canvas.backgroundSource = desktop }
        if let preset {
            fresh = preset.applying(to: fresh, backgroundOverride: preset.backgroundAsset?.availableSource)
            if !useCrop { fresh.canvas.crop = .full }
        }
        fresh.prepareRecordingCursor(theme: cursorTheme)
        return fresh
    }
}

extension RecorderProject {
    /// Only the initial desktop take uses these defaults. Explicitly applying
    /// a preset in the editor and reopening a document use their authored sizes.
    mutating func prepareRecordingCursor(theme: CursorAssetID?, visible: Bool? = nil) {
        guard capture.source.capturesDesktop else { return }
        let show = visible ?? cursorStyle.isVisible
        cursorStyle.size = CursorStyle.recordingSize
        if let theme { cursorStyle.assetID = theme }
        cursorStyle.isVisible = show
    }
}
