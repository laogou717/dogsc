import Foundation

/// Appearance belongs to the whole programme. Old projects and presets can
/// omit it without rewriting their keyboard events or enabling capture.
public struct KeyboardHintStyle: Codable, Equatable, Sendable {
    public static let scaleRange = 0.5...1.6
    public static let opacityRange = 0.0...1.0
    public static let defaultBackgroundOpacity = 0.81
    public var scale: Double
    public var opacity: Double
    public var backgroundOpacity: Double

    public init(scale: Double = 1, opacity: Double = 1, backgroundOpacity: Double = Self.defaultBackgroundOpacity) {
        self.scale = scale
        self.opacity = opacity
        self.backgroundOpacity = backgroundOpacity
    }

    public var normalized: Self {
        Self(scale: min(Self.scaleRange.upperBound, max(Self.scaleRange.lowerBound, scale)),
             opacity: min(1, max(0, opacity)),
             backgroundOpacity: min(1, max(0, backgroundOpacity)))
    }
}

/// Identifies an event within one use of a recording. Source ticks do not
/// move when the programme is trimmed, rearranged or played at another rate.
public struct KeyboardMarker: Identifiable, Equatable, Sendable {
    public struct ID: Hashable, Sendable {
        public let segmentID: UUID
        public let tick: Int

        static func tick(_ sourceTime: Double) -> Int {
            Int(clamping: Int64(exactly: (sourceTime * 1_000_000).rounded()) ?? Int64.max)
        }
    }

    public let id: ID
    public let activity: KeyboardActivity
    public let time: TimeInterval
    public fileprivate(set) var endTime: TimeInterval
    var joinsPrevious = false
}

/// Only exceptions are persisted. The pointer stream is read-only, including
/// when a hint is deleted. No key codes, characters or text are retained.
public struct KeyboardHintEdit: Equatable, Codable, Sendable {
    public var hidden = false
    public var muted = false
    public var removed = false
    // A manually timed hint takes over the original event in this occurrence.
    var timingGroup: UUID?

    public init() {}
    public var suppressesPicture: Bool { hidden || removed }
    public var suppressesSound: Bool { muted || removed }
}

public struct KeyboardHintEdits: Equatable, Codable, Sendable {
    // String and Int keys give deterministic JSON objects for export hashes.
    private var segments: [String: [Int: KeyboardHintEdit]] = [:]

    // Optional so existing documents keep their compact per-event edits.
    var parts: [String: [KeyboardPart]]?

    public init() {}

    public subscript(_ id: KeyboardMarker.ID) -> KeyboardHintEdit {
        get { segments[id.segmentID.uuidString]?[id.tick] ?? KeyboardHintEdit() }
        set {
            let key = id.segmentID.uuidString
            if newValue == KeyboardHintEdit() {
                segments[key]?[id.tick] = nil
                if segments[key]?.isEmpty == true { segments[key] = nil }
            } else {
                segments[key, default: [:]][id.tick] = newValue
            }
        }
    }

    var isEmpty: Bool { segments.isEmpty && parts == nil }
    public var silentMarkers: Set<KeyboardMarker.ID> {
        var ids: Set<KeyboardMarker.ID> = []
        for (segment, changes) in segments {
            guard let id = UUID(uuidString: segment) else { continue }
            let samples = Dictionary(grouping: parts?[segment] ?? [], by: \.group)
            for (tick, edit) in changes {
                if let group = edit.timingGroup {
                    // A trim removes only strokes outside the retained range.
                    // Extending an edge can recover them, never synthesize new ones.
                    if samples[group]?.contains(where: { $0.contains(tick) && !$0.edit.suppressesSound }) == true {
                        continue
                    }
                } else if !edit.suppressesSound { continue }
                ids.insert(.init(segmentID: id, tick: tick))
            }
        }
        return ids
    }

    mutating func split(_ original: UUID, at sourceTime: Double, right: UUID) {
        splitParts(original, at: sourceTime, right: right)
        guard let values = segments[original.uuidString] else { return }
        let cut = KeyboardMarker.ID.tick(sourceTime)
        let left = values.filter { $0.key < cut }
        let tail = values.filter { $0.key >= cut }
        segments[original.uuidString] = left.isEmpty ? nil : left
        segments[right.uuidString] = tail.isEmpty ? nil : tail
    }

    /// Also used when an export snapshot rejoins a continuous recording.
    public mutating func merge(_ next: UUID, into previous: UUID) {
        guard next != previous else { return }
        mergeParts(next, into: previous)
        guard let values = segments.removeValue(forKey: next.uuidString) else { return }
        segments[previous.uuidString, default: [:]].merge(values) { _, right in right }
    }
}

extension ProjectPointerTrack {
    static func makeKeyboardMarkers(_ segments: [ProjectPointerTrackSegment], map: TimelineMap) -> [KeyboardMarker] {
        var result: [KeyboardMarker] = []
        for segment in segments {
            let start = result.count
            for event in segment.track.keyboardEvents {
                guard let activity = event.keyboardActivity, event.time >= segment.outputRange.start,
                      event.time < segment.outputRange.end,
                      let source = map.sourcePosition(atOutputTime: event.time) else { continue }
                let id = KeyboardMarker.ID(segmentID: source.segmentID, tick: KeyboardMarker.ID.tick(source.time))
                let hold = activity == .typing ? 1.25 : 1.05
                var marker = KeyboardMarker(id: id, activity: activity, time: event.time,
                                            endTime: min(event.time + hold, segment.outputRange.end))
                if result.count > start {
                    let previous = result.count - 1
                    // Joining only affects the displayed run. Audio keeps
                    // every original input timestamp and its own suppression.
                    // The recording already tells us whether typing resumes.
                    // Bridge brief thinking pauses without extending the tail
                    // after the last press or crossing a shortcut / hard cut.
                    let joins = activity == .typing && result[previous].activity == .typing
                        && event.time - result[previous].time <= 1.8
                    if joins {
                        result[previous].endTime = event.time
                    } else {
                        result[previous].endTime = min(result[previous].endTime, event.time)
                    }
                    marker.joinsPrevious = joins
                }
                result.append(marker)
            }
        }
        return result
    }

    public func keyboardHint(at time: TimeInterval, edits: KeyboardHintEdits? = nil,
                             style: KeyboardHintStyle? = nil) -> FrameKeyboardHint? {
        let windows = keyboardWindows(edits: edits)
        var low = 0, high = windows.count
        while low < high {
            let mid = (low + high) / 2
            if windows[mid].startTime <= time { low = mid + 1 } else { high = mid }
        }
        guard low > 0 else { return nil }
        let window = windows[low - 1]
        let start = window.startTime, end = window.endTime
        guard time < end else { return nil }
        let enter = (time - start) / min(0.39, (end - start) * 0.62)
        let leave = (end - time) / min(0.205, (end - start) * 0.32)
        let eased = min(RecordingLens.ease.value(at: enter), 1 - RecordingLens.ease.value(at: 1 - leave))
        let phase = window.activity == .typing ? (time - start).truncatingRemainder(dividingBy: 1) : 0
        return FrameKeyboardHint(activity: window.activity, visibility: eased, typingPhase: phase,
                                 style: style?.normalized ?? .init())
    }
}
