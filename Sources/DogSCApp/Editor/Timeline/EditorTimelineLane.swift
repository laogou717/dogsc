import Foundation

enum TimelinePostLane: String, CaseIterable {
    case titles, layers, subtitles, effects, audio

    var visibilityKey: String { self == .layers ? "pictures" : rawValue }

    var title: String {
        switch self {
        case .titles: "标题"
        case .subtitles: "字幕"
        case .layers: "画面层"
        case .effects: "画面效果"
        case .audio: "音频"
        }
    }

    var symbol: String {
        switch self {
        case .titles: "textformat"
        case .subtitles: "captions.bubble"
        case .layers: "square.3.layers.3d"
        case .effects: "circle.dotted"
        case .audio: "waveform"
        }
    }
}

enum TimelineLane: Hashable {
    case subtitles
    case titles(Int)
    case layer(Int)
    case screenEffects
    case effects
    case audio(Int)
    case groupHeader(TimelinePostLane)
    case moreLayers(Int)

    var visualLayer: Int? {
        switch self {
        case let .titles(index), let .layer(index): index
        default: nil
        }
    }

    var visibilityGroup: TimelinePostLane {
        if case .titles = self { return .titles }
        return group
    }

    var group: TimelinePostLane {
        switch self {
        case .subtitles: .subtitles
        case .layer, .titles, .moreLayers: .layers
        case .screenEffects, .effects: .effects
        case .audio: .audio
        case let .groupHeader(group): group
        }
    }

    var holdsClips: Bool {
        switch self {
        case .groupHeader, .moreLayers: false
        default: true
        }
    }

#if !DOGSC_HEADLESS_ONLY
    func contains(_ clip: TimelineOverlayClip) -> Bool {
        if case let .groupHeader(group) = self { return clip.lane.group == group }
        return self == clip.lane
    }
#endif
}
