import AppKit
import Foundation
import RecorderCore
import SwiftUI

/// Localizes labels that are assembled as `String` values rather than passed
/// to SwiftUI as localization keys. Keeping this at the app boundary also
/// avoids coupling RecorderCore's persisted raw values to the UI language.
func appLocalized(_ key: String) -> String {
    AppLocalization.shared.localizedString(key)
}

/// Core errors retain their stable domain values. Translate their presentation
/// here, preserving associated versions, diagnostics and user-authored names.
func appErrorDescription(_ error: any Error) -> String {
    if let schema = error as? ProjectSchemaError {
        switch schema {
        case let .unsupportedLegacyVersion(found, minimumSupported):
            return String(format: appLocalized("项目版本 %ld 过旧；当前应用最低支持版本 %ld。"), found, minimumSupported)
        case let .unsupportedFutureVersion(found, current):
            return String(format: appLocalized("项目版本 %ld 来自更新的应用；当前应用只支持到版本 %ld，为避免损坏项目已停止打开。"), found, current)
        case let .refusingToEncodeUnsupportedVersion(found, supportedRange):
            return String(format: appLocalized("拒绝写入项目版本 %ld；可写入版本范围为 %ld...%ld。"), found, supportedRange.lowerBound, supportedRange.upperBound)
        case let .refusingToEncodeFutureVersion(found, current):
            return String(format: appLocalized("拒绝用当前应用覆盖未来项目版本 %ld；当前应用只支持到版本 %ld。"), found, current)
        }
    }
    if let validation = error as? ProjectValidationError {
        switch validation {
        case let .invalidCanvas(reason):
            return String(format: appLocalized("画布参数无效：%@"), appLocalized(reason))
        case let .invalidCamera(reason):
            return String(format: appLocalized("摄像头参数无效：%@"), appLocalized(reason))
        case let .invalidAudio(reason):
            return String(format: appLocalized("音频参数无效：%@"), appLocalized(reason))
        case let .invalidCursor(reason):
            return String(format: appLocalized("光标参数无效：%@"), appLocalized(reason))
        case let .invalidMotion(reason):
            return String(format: appLocalized("动画参数无效：%@"), appLocalized(reason))
        case let .invalidOpening(reason):
            return String(format: appLocalized("开场编排参数无效：%@"), appLocalized(reason))
        case let .invalidZoom(_, reason):
            return String(format: appLocalized("缩放片段无效：%@"), appLocalized(reason))
        case let .invalidTimeline(reason):
            return String(format: appLocalized("时间线无效：%@"), appLocalized(reason))
        case .duplicateZoomID, .overlappingZoom:
            return appLocalized(validation.localizedDescription)
        }
    }
    if let editing = error as? ProjectTimelineEditingError {
        switch editing {
        case let .duplicateClipID(track, _):
            return String(format: appLocalized("%@轨道中存在重复片段。"), appTimelineTrackName(track))
        case let .missingClip(track, _):
            return String(format: appLocalized("%@轨道中找不到要编辑的片段。"), appTimelineTrackName(track))
        case let .mismatchedClipID(track, _, _):
            return String(format: appLocalized("%@轨道中的片段已发生变化，请重新选择后再试。"), appTimelineTrackName(track))
        case let .invalidClip(track, _):
            return String(format: appLocalized("%@轨道中存在无效片段。"), appTimelineTrackName(track))
        case let .overlappingClips(track, _, _):
            return String(format: appLocalized("%@轨道中的片段发生重叠。"), appTimelineTrackName(track))
        default:
            return appLocalized(editing.localizedDescription)
        }
    }
    return appLocalized(error.localizedDescription)
}

private func appTimelineTrackName(_ track: ProjectTimelineTrack) -> String {
    switch track {
    case .primaryRecording: appLocalized("主片段")
    case .zoom: appLocalized("缩放")
    case .screenMotion: appLocalized("屏幕 3D")
    case .cameraMotion: appLocalized("摄像运动")
    case .screenEffect: appLocalized("画面效果")
    case .mosaic: appLocalized("打码")
    case .sticker: appLocalized("贴图")
    case .animation: appLocalized("动效")
    }
}

enum AppLanguagePreference: String, CaseIterable, Identifiable {
    case system
    case simplifiedChinese = "zh-Hans"
    case english = "en"

    var id: Self { self }

    var label: String {
        switch self {
        case .system: appLocalized("跟随系统")
        case .simplifiedChinese: appLocalized("简体中文")
        case .english: "English"
        }
    }

    var preferredLanguages: [String]? {
        self == .system ? nil : [rawValue]
    }

    init(preferredLanguages: [String]?) {
        guard let language = preferredLanguages?.first?.lowercased() else {
            self = .system
            return
        }
        if language == "en" || language.hasPrefix("en-") {
            self = .english
        } else if language == "zh-hans" || language.hasPrefix("zh-hans-")
                    || language == "zh-cn" || language == "zh-sg" {
            self = .simplifiedChinese
        } else {
            self = .system
        }
    }
}

/// The native application-domain override remains the single saved preference.
/// App-owned UI observes a live bundle/locale without rebuilding its sessions.
@MainActor
final class AppLanguageSettings: ObservableObject {
    static let shared = AppLanguageSettings()

    @Published private(set) var selection: AppLanguagePreference
    private var systemLocaleObserver: NSObjectProtocol?

    private init() {
        selection = AppLanguagePreference(preferredLanguages: AppPreferences.applicationLanguageOverride)
        AppLocalization.shared.apply(selection)
        systemLocaleObserver = NotificationCenter.default.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                if self?.selection == .system { self?.refreshFromPreferences() }
            }
        }
    }

    func select(_ preference: AppLanguagePreference) {
        AppPreferences.setLanguagePreference(preference)
        refreshFromPreferences()
    }

    func refreshFromPreferences() {
        let preference = AppLanguagePreference(preferredLanguages: AppPreferences.applicationLanguageOverride)
        // Language is a content update, never a page transition or a session
        // replacement. Publish native labels in the same nonanimated change.
        withTransaction(Transaction(animation: nil)) {
            let changed = AppLocalization.shared.apply(preference)
            if selection != preference { selection = preference }
            if changed { NotificationCenter.default.post(name: .appLanguageDidChange, object: nil) }
        }
    }

}

enum AppAppearancePreference: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: Self { self }

    var label: String {
        switch self {
        case .system: appLocalized("跟随系统")
        case .light: appLocalized("浅色")
        case .dark: appLocalized("深色")
        }
    }


    var appKitAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

enum RecordingCameraPreviewShape: String, CaseIterable, Identifiable {
    case circle
    case roundedSquare
    case sourceAspect

    var id: String { rawValue }

    var label: String {
        switch self {
        case .circle: return appLocalized("圆形")
        case .roundedSquare: return appLocalized("圆角方形")
        case .sourceAspect: return appLocalized("画面比例")
        }
    }
}

/// App-level creation preferences for newly pasted/imported stickers. These
/// are deliberately limited to authoring intent that is useful across assets;
/// geometry, timing and layer order remain unique to every new sticker.
private struct RememberedStickerCreationDefaults: Codable, Equatable {
    var version = 1
    var animation: StickerAnimationPreset
    /// Optional only for decoding creation defaults written before the shared
    /// motion model existed. New snapshots always store an explicit value.
    var animationCurve: ElementMotionCurve?
    var exitAnimation: StickerAnimationPreset?
    var enterDuration: TimeInterval
    var exitDuration: TimeInterval
    var backdropBlur: Double
    var backdropBlurIncludesCamera: Bool
    var hidesScreen: Bool
    var hidesCamera: Bool

    static let standard = Self(
        animation: .pop,
        animationCurve: .swift,
        exitAnimation: nil,
        enterDuration: 0.45,
        exitDuration: 0.3,
        backdropBlur: 20,
        backdropBlurIncludesCamera: false,
        hidesScreen: false,
        hidesCamera: false
    )

    init(
        animation: StickerAnimationPreset,
        animationCurve: ElementMotionCurve? = .swift,
        exitAnimation: StickerAnimationPreset?,
        enterDuration: TimeInterval,
        exitDuration: TimeInterval,
        backdropBlur: Double,
        backdropBlurIncludesCamera: Bool,
        hidesScreen: Bool,
        hidesCamera: Bool
    ) {
        self.animation = animation
        self.animationCurve = animationCurve
        self.exitAnimation = exitAnimation
        self.enterDuration = enterDuration
        self.exitDuration = exitDuration
        self.backdropBlur = backdropBlur
        self.backdropBlurIncludesCamera = backdropBlurIncludesCamera
        self.hidesScreen = hidesScreen
        self.hidesCamera = hidesCamera
        normalize()
    }

    init(sticker: StickerClip) {
        self.init(
            animation: sticker.animation,
            animationCurve: sticker.animationCurve,
            exitAnimation: sticker.exitAnimation,
            enterDuration: sticker.enterDuration,
            exitDuration: sticker.exitDuration,
            backdropBlur: sticker.backdropBlur,
            backdropBlurIncludesCamera: sticker.backdropBlurIncludesCamera,
            hidesScreen: sticker.hidesScreen,
            hidesCamera: sticker.hidesCamera
        )
    }

    mutating func normalize() {
        enterDuration = min(max(enterDuration.isFinite ? enterDuration : 0.45, 0), 2)
        exitDuration = min(max(exitDuration.isFinite ? exitDuration : 0.3, 0), 2)
        backdropBlur = min(max(backdropBlur.isFinite ? backdropBlur : 20, 0), 60)
    }

    func apply(to sticker: inout StickerClip) {
        sticker.animation = animation
        sticker.animationCurve = animationCurve ?? .swift
        sticker.exitAnimation = exitAnimation
        sticker.enterDuration = enterDuration
        sticker.exitDuration = exitDuration
        sticker.backdropBlur = backdropBlur
        sticker.backdropBlurIncludesCamera = backdropBlurIncludesCamera
        sticker.hidesScreen = hidesScreen
        sticker.hidesCamera = hidesCamera
    }
}

/// Timeline rows are editor presentation, not authored video state. Keeping
/// this bit set outside `RecorderProject` lets a user hide a busy row without
/// deleting its clips or changing preview/export output.
struct EditorTimelineTrackVisibility: OptionSet, Equatable, Sendable {
    let rawValue: Int

    static let zoom = Self(rawValue: 1 << 0)
    static let screenMotion = Self(rawValue: 1 << 1)
    static let cameraMotion = Self(rawValue: 1 << 2)
    static let mosaic = Self(rawValue: 1 << 3)
    static let sticker = Self(rawValue: 1 << 4)
    static let overlays = Self(rawValue: mosaic.rawValue | sticker.rawValue)

    static func initial(for _: RecorderProject) -> Self {
        // Keep the first timeline view focused on cutting plus the default
        // zoom lane. Existing animations still play; their rows appear only
        // after the editor explicitly asks for them from the track menu.
        [.zoom]
    }
}

extension Notification.Name {
    static let recordingCameraPreviewShapeDidChange = Notification.Name(
        "cn.laogou.dogsc.recording-camera-preview-shape-did-change"
    )
}

enum AppPreferences {
    private static let applicationLanguagesKey = "AppleLanguages"
    static let appearancePreferenceKey = "app.appearance"
    static let exportCompletionSoundEnabledKey =
        "cn.laogou.dogsc.export-completion-sound-enabled"
    static let recordsKeyboardHintsKey = "cn.laogou.dogsc.capture.keyboard-hints"
    static let audioLoudnessNormalizationEnabledKey =
        "cn.laogou.dogsc.audio-loudness-normalization-enabled"
    static let previewResolutionModeKey = "editor.previewResolutionMode"
    static let editorTimelineHoverPreviewEnabledKey =
        "editor.timeline.hover-preview-enabled"
    private static let editorTimelineTrackVisibilityPrefix =
        "editor.timeline.visible-tracks"
    private static let editorTimelineTrackVisibilityStablePrefix =
        "editor.timeline.visible-tracks.v2"
    private static let editorTimelineTrackVisibilityMigratedKey =
        "editor.timeline.visible-tracks.legacy-migrated.v1"
    private static let editorTimelineZoomPrefix =
        "editor.timeline.zoom.v1"
    static let recordingCameraPreviewShapeKey =
        "recording.cameraPreviewShape"
    static let editorWindowFrameAutosaveName =
        "cn.laogou.dogsc.editor-window-frame"
    static let editorWindowFullScreenKey =
        "cn.laogou.dogsc.editor-window-full-screen"
    /// Remembers whether the editor was filled to its screen's visible work
    /// area (non-fullscreen maximized). Defaults to true so fresh opens and
    /// cross-display moves fill the active monitor instead of shrinking to a
    /// smaller display's saved pixel dimensions.
    static let editorWindowFilledKey =
        "cn.laogou.dogsc.editor-window-filled"

    static var editorWindowPrefersFilled: Bool {
        get {
            let defaults = UserDefaults.standard
            guard defaults.object(forKey: editorWindowFilledKey) != nil else { return true }
            return defaults.bool(forKey: editorWindowFilledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: editorWindowFilledKey)
        }
    }
    static let exportDirectoryKey =
        "cn.laogou.dogsc.export-directory"
    private static let overlayCameraAboveKey = "editor.video.last-camera-above"
    private static let stickerCreationDefaultsKey =
        "editor.sticker.last-used-creation-defaults.v1"
    private static let zoomCreationScaleKey =
        "editor.zoom.last-used-creation-scale.v1"
    private static let cursorThemeKey = "recording.last-picked-cursor-theme.v1"
    /// Same key the timeline's magnet toggle stores (default off).
    static let editorTimelineSnappingEnabledKey = "editorTimelineSnappingEnabled"
    /// Defaults for newly created recordings. Existing media keeps its authored timing.
    static let exportDefaultResolutionKey = "export.defaultResolution"
    static let exportDefaultFrameRateKey = "export.defaultFrameRate"
    static let exportDefaultCodecKey = "export.defaultCodec"
    static let exportDefaultQualityKey = "export.defaultQuality"
    static let recordingFrameRateKey = "recording.frameRate"
    static let compactWindowRecordingKey = "recording.compactHEVCWindow"
    static let recordingCameraPreviewVisibleKey = "recording.cameraPreviewVisible"
    static let recordingShowsPointerKey = "recording.showsPointer"
    static let recordingHidesDesktopIconsKey = "recording.hidesDesktopIcons"
    static let recordingHidesDockKey = "recording.hidesDock"

    static var applicationLanguageOverride: [String]? {
        guard let identifier = Bundle.main.bundleIdentifier else { return nil }
        // Reading only this domain distinguishes Follow System from the
        // global preferred-language list inherited by UserDefaults.standard.
        return UserDefaults.standard.persistentDomain(forName: identifier)?[
            applicationLanguagesKey
        ] as? [String]
    }

    static func setLanguagePreference(_ preference: AppLanguagePreference) {
        if let languages = preference.preferredLanguages {
            UserDefaults.standard.set(languages, forKey: applicationLanguagesKey)
        } else {
            UserDefaults.standard.removeObject(forKey: applicationLanguagesKey)
        }
    }

    static func newVideoCameraMode(in defaults: UserDefaults = .standard) -> VideoCameraMode {
        (defaults.object(forKey: overlayCameraAboveKey) as? Bool ?? true) ? .pictureInPicture : .videoInFront
    }

    static func rememberVideoCameraAbove(_ above: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(above, forKey: overlayCameraAboveKey)
    }

    static var appearancePreference: AppAppearancePreference {
        AppAppearancePreference(
            rawValue: UserDefaults.standard.string(forKey: appearancePreferenceKey) ?? ""
        ) ?? .dark
    }

    @MainActor
    static func applyAppearancePreferenceToOpenWindows() {
        let appearance = appearancePreference.appKitAppearance
        // A single preference governs existing and future windows. Inherit
        // NSApp for System so macOS changes continue to propagate naturally.
        let windows = NSApplication.shared.windows
        for window in windows where window.identifier?.rawValue == "cn.laogou.dogsc.editor-window" {
            WindowAppearanceTransition.apply(appearance, to: window)
        }
        NSApplication.shared.appearance = appearance
        for window in windows { window.appearance = nil }
    }

    static var isExportCompletionSoundEnabled: Bool {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: exportCompletionSoundEnabledKey) != nil else {
            return true
        }
        return defaults.bool(forKey: exportCompletionSoundEnabledKey)
    }

    static var isAudioLoudnessNormalizationEnabled: Bool {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: audioLoudnessNormalizationEnabledKey) != nil else {
            return true
        }
        return defaults.bool(forKey: audioLoudnessNormalizationEnabledKey)
    }


    static func timelineTrackVisibility(
        for project: RecorderProject
    ) -> EditorTimelineTrackVisibility {
        let defaults = UserDefaults.standard
        let stableKey = timelineTrackVisibilityKey(for: project)
        if defaults.object(forKey: stableKey) != nil {
            return EditorTimelineTrackVisibility(
                rawValue: defaults.integer(forKey: stableKey)
            )
        }

        // The original key used in-memory millisecond precision, but
        // JSONEncoder's ISO-8601 project date is restored at whole-second
        // precision. Migrate all legacy keys in a single pass once so opening
        // projects never copies the full UserDefaults dictionary again.
        migrateLegacyTimelineTrackVisibilitiesIfNeeded(in: defaults)
        if defaults.object(forKey: stableKey) != nil {
            return EditorTimelineTrackVisibility(
                rawValue: defaults.integer(forKey: stableKey)
            )
        }
        return .initial(for: project)
    }

    static func rememberTimelineTrackVisibility(
        _ visibility: EditorTimelineTrackVisibility,
        for project: RecorderProject
    ) {
        UserDefaults.standard.set(
            visibility.rawValue,
            forKey: timelineTrackVisibilityKey(for: project)
        )
    }

    static func timelineZoom(for project: RecorderProject) -> Double {
        let defaults = UserDefaults.standard
        let key = "\(editorTimelineZoomPrefix).\(projectPresentationIdentity(for: project))"
        guard defaults.object(forKey: key) != nil else { return 1 }
        let value = defaults.double(forKey: key)
        return EditorTimelineZoomPolicy.clamped(value)
    }

    static func rememberTimelineZoom(_ zoom: Double, for project: RecorderProject) {
        let value = EditorTimelineZoomPolicy.clamped(zoom)
        UserDefaults.standard.set(
            value,
            forKey: "\(editorTimelineZoomPrefix).\(projectPresentationIdentity(for: project))"
        )
    }

    /// Newly drawn zoom clips inherit the last scale the user deliberately
    /// committed on an existing clip. Timing and focus remain unique to the
    /// new range, so reusing a scale never moves an older composition choice
    /// into an unrelated part of the recording.
    static var rememberedZoomCreationScale: Double {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: zoomCreationScaleKey) != nil else {
            return 1.6
        }
        let stored = defaults.double(forKey: zoomCreationScaleKey)
        guard stored.isFinite else { return 1.6 }
        return min(max(stored, 1), 6)
    }

    /// Only an explicit choice in the cursor picker sets this value. Recorded
    /// roles, visibility changes and opening a project never choose a theme.
    static func rememberedCursorTheme(in defaults: UserDefaults = .standard) -> CursorAssetID? {
        guard let raw = defaults.string(forKey: cursorThemeKey) else { return nil }
        let id = CursorAssetID(rawValue: raw)
        return CursorAssetLibrary.isSelectableTheme(id) ? id : nil
    }

    static func rememberCursorTheme(_ id: CursorAssetID, in defaults: UserDefaults = .standard) {
        guard CursorAssetLibrary.isSelectableTheme(id) else { return }
        defaults.set(id.rawValue, forKey: cursorThemeKey)
    }

    static var rememberedScreenMotionCreationStyle: ScreenMotionCreationStyle? {
        guard let data = UserDefaults.standard.data(forKey: "editor.screenMotionCreationStyle"),
              let style = try? JSONDecoder().decode(ScreenMotionCreationStyle.self, from: data),
              style.isValid else { return nil }
        return style
    }

    static func rememberScreenMotionCreationStyle(_ style: ScreenMotionCreationStyle) {
        guard style.isValid, let data = try? JSONEncoder().encode(style) else { return }
        UserDefaults.standard.set(data, forKey: "editor.screenMotionCreationStyle")
    }

    static func rememberZoomCreationScale(_ scale: Double) {
        guard scale.isFinite else { return }
        UserDefaults.standard.set(
            min(max(scale, 1), 6),
            forKey: zoomCreationScaleKey
        )
    }

    /// `createdAt` survives package renames and keeps editor chrome outside
    /// project.json. Use the precision that actually survives the project's
    /// ISO-8601 round trip; in-memory sub-second precision is not a stable ID.
    static func projectPresentationIdentity(for project: RecorderProject) -> String {
        String(Int64(floor(project.createdAt.timeIntervalSinceReferenceDate)))
    }

    private static func timelineTrackVisibilityKey(for project: RecorderProject) -> String {
        "\(editorTimelineTrackVisibilityStablePrefix).\(projectPresentationIdentity(for: project))"
    }

    private static func migrateLegacyTimelineTrackVisibilitiesIfNeeded(
        in defaults: UserDefaults
    ) {
        guard !defaults.bool(forKey: editorTimelineTrackVisibilityMigratedKey) else { return }
        let prefix = editorTimelineTrackVisibilityPrefix + "."
        var latestBySecond: [Int64: (milliseconds: Int64, rawValue: Int)] = [:]
        for (key, value) in defaults.dictionaryRepresentation() {
            guard key.hasPrefix(prefix),
                  let milliseconds = Int64(key.dropFirst(prefix.count)) else { continue }
            let rawValue = (value as? NSNumber)?.intValue ?? defaults.integer(forKey: key)
            let second = milliseconds / 1_000
            if let existing = latestBySecond[second], existing.milliseconds >= milliseconds {
                continue
            }
            latestBySecond[second] = (milliseconds, rawValue)
        }
        for (second, entry) in latestBySecond {
            let stableKey = "\(editorTimelineTrackVisibilityStablePrefix).\(second)"
            if defaults.object(forKey: stableKey) == nil {
                defaults.set(entry.rawValue, forKey: stableKey)
            }
        }
        defaults.set(true, forKey: editorTimelineTrackVisibilityMigratedKey)
    }


    static var recordingCameraPreviewShape: RecordingCameraPreviewShape {
        let rawValue = UserDefaults.standard.string(
            forKey: recordingCameraPreviewShapeKey
        )
        return rawValue.flatMap(RecordingCameraPreviewShape.init(rawValue:))
            ?? .circle
    }

    static var isDefaultSystemAudioRecordingEnabled: Bool {
        let defaults = UserDefaults.standard
        guard defaults.object(
            forKey: CaptureDevicePreferenceKey.systemAudioEnabled
        ) != nil else { return true }
        return defaults.bool(forKey: CaptureDevicePreferenceKey.systemAudioEnabled)
    }

    static var defaultSystemAudioScope: SystemAudioScope {
        let rawValue = UserDefaults.standard.string(
            forKey: CaptureDevicePreferenceKey.systemAudioScope
        )
        // Older English builds persisted the visible label instead of the enum key.
        if rawValue == "Selected Window App" { return .selectedApplication }
        return rawValue.flatMap(SystemAudioScope.init(rawValue:)) ?? .all
    }

    static var isDefaultMicrophoneRecordingEnabled: Bool {
        UserDefaults.standard.bool(
            forKey: CaptureDevicePreferenceKey.microphoneEnabled
        )
    }

    static var exportDirectoryURL: URL {
        if let path = UserDefaults.standard.string(forKey: exportDirectoryKey),
           !path.isEmpty,
           FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let movies = FileManager.default.urls(
            for: .moviesDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return movies
            .appendingPathComponent("DogSC", isDirectory: true)
            .appendingPathComponent("导出", isDirectory: true)
    }

    static func rememberExportDirectory(_ url: URL) {
        UserDefaults.standard.set(
            url.standardizedFileURL.path,
            forKey: exportDirectoryKey
        )
    }

    @MainActor
    static func openFolderInFinder(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    static func applyRememberedStickerCreationDefaults(to sticker: inout StickerClip) {
        var defaults = rememberedStickerCreationDefaults
        defaults.normalize()
        defaults.apply(to: &sticker)
    }

    /// Save only after an existing sticker's inheritable fields actually
    /// changed. Merely selecting, moving, resizing or rotating an old sticker
    /// must never replace the user's next-sticker creation preference.
    static func rememberStickerCreationDefaultsIfChanged(
        before: StickerClip,
        after: StickerClip
    ) {
        let previous = RememberedStickerCreationDefaults(sticker: before)
        let updated = RememberedStickerCreationDefaults(sticker: after)
        guard previous != updated,
              let data = try? JSONEncoder().encode(updated) else { return }
        UserDefaults.standard.set(data, forKey: stickerCreationDefaultsKey)
    }

    private static var rememberedStickerCreationDefaults: RememberedStickerCreationDefaults {
        guard let data = UserDefaults.standard.data(forKey: stickerCreationDefaultsKey),
              var decoded = try? JSONDecoder().decode(
                  RememberedStickerCreationDefaults.self,
                  from: data
              ),
              decoded.version == 1 else {
            return .standard
        }
        decoded.normalize()
        return decoded
    }

    static func setExportDirectory(_ url: URL) throws {
        let folder = url.standardizedFileURL
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true
        )
        rememberExportDirectory(folder)
    }

    static func playExportCompletionSound() {
        guard isExportCompletionSoundEnabled else { return }
        NSSound(named: NSSound.Name("Glass"))?.play()
    }

    static func resetRememberedEditorWindowState() {
        let defaults = UserDefaults.standard
        defaults.removeObject(
            forKey: "NSWindow Frame \(editorWindowFrameAutosaveName)"
        )
        defaults.removeObject(forKey: editorWindowFullScreenKey)
        defaults.removeObject(forKey: editorWindowFilledKey)
    }
}

/// Read defaults at the boundary of a new take. Loaded projects keep their
/// exact export contract, including resolutions chosen in the editor.
struct RecordingDefaults {
    let hidesDesktopFiles: Bool
    let hidesDock: Bool
    let showsCameraPreview: Bool
    let exportResolution: CanvasResolution?
    private let exportFrameRate: OutputFrameRate?
    private let exportCodec: ExportVideoCodec?
    private let exportQuality: ExportQuality?

    init(_ defaults: UserDefaults = .standard) {
        hidesDesktopFiles = defaults.bool(forKey: AppPreferences.recordingHidesDesktopIconsKey)
        hidesDock = defaults.bool(forKey: AppPreferences.recordingHidesDockKey)
        showsCameraPreview = defaults.object(forKey: AppPreferences.recordingCameraPreviewVisibleKey) as? Bool ?? true
        exportResolution = defaults.string(forKey: AppPreferences.exportDefaultResolutionKey)
            .flatMap(CanvasResolution.init(rawValue:))
        let fps = defaults.integer(forKey: AppPreferences.exportDefaultFrameRateKey)
        exportFrameRate = OutputFrameRate.exportProductChoices.first { $0.rawValue == fps }
        exportCodec = defaults.string(forKey: AppPreferences.exportDefaultCodecKey)
            .flatMap(ExportVideoCodec.init(rawValue:))
        exportQuality = defaults.string(forKey: AppPreferences.exportDefaultQualityKey)
            .flatMap(ExportQuality.init(rawValue:))
    }

    func applying(to settings: ExportSettings) -> ExportSettings {
        var next = settings
        if let exportResolution { next.resolution = exportResolution }
        if let exportFrameRate { next.frameRate = exportFrameRate }
        if let exportCodec { next.videoCodec = exportCodec }
        if let exportQuality { next.quality = exportQuality }
        return next
    }

    /// A project-only adjustment must not become the baseline for the next take.
    var exportSettings: ExportSettings { applying(to: ExportSettings()) }

    static func rememberExport(_ settings: ExportSettings, in defaults: UserDefaults = .standard) {
        guard OutputFrameRate.exportProductChoices.contains(settings.frameRate) else { return }
        defaults.set(settings.resolution.rawValue, forKey: AppPreferences.exportDefaultResolutionKey)
        defaults.set(settings.frameRate.rawValue, forKey: AppPreferences.exportDefaultFrameRateKey)
        defaults.set((settings.videoCodec ?? .h264).rawValue, forKey: AppPreferences.exportDefaultCodecKey)
        defaults.set(settings.quality.rawValue, forKey: AppPreferences.exportDefaultQualityKey)
    }
}
