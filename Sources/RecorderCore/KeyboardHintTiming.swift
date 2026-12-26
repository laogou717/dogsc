import Foundation

/// The same recording can be used more than once. Each occurrence owns just
/// the part of an adjusted hint that falls in its source interval. The UUID
/// survives a razor cut in the *video*, whereas splitting a hint creates two.
struct KeyboardPart: Codable, Equatable, Sendable {
    let id: UUID
    let group: UUID
    let activity: KeyboardActivity
    var start: Double
    var end: Double
    var edit: KeyboardHintEdit

    func contains(_ tick: Int) -> Bool {
        KeyboardMarker.ID.tick(start) <= tick && tick < KeyboardMarker.ID.tick(end)
    }
}

extension KeyboardHintEdits {
    mutating func splitParts(_ original: UUID, at cut: Double, right: UUID) {
        guard let pieces = parts?.removeValue(forKey: original.uuidString) else { return }
        for var piece in pieces {
            if piece.end > cut {
                var tail = piece
                tail.start = max(tail.start, cut)
                parts?[right.uuidString, default: []].append(tail)
            }
            if piece.start < cut {
                piece.end = min(piece.end, cut)
                parts?[original.uuidString, default: []].append(piece)
            }
        }
    }

    mutating func mergeParts(_ next: UUID, into previous: UUID) {
        guard let pieces = parts?.removeValue(forKey: next.uuidString) else { return }
        var joined = parts?[previous.uuidString] ?? []
        for piece in pieces {
            if let i = joined.firstIndex(where: {
                $0.id == piece.id && $0.edit == piece.edit && abs($0.end - piece.start) < 1e-7
            }) {
                joined[i].end = piece.end
            } else {
                joined.append(piece)
            }
        }
        parts?[previous.uuidString] = joined
    }
}

struct KeyboardRun: Equatable, Sendable {
    struct Clock: Equatable, Sendable {
        let id: UUID
        let sourceStart, sourceEnd, rate, start, end: Double

        func source(_ time: Double) -> Double { sourceStart + (time - start) * rate }
        func output(_ time: Double) -> Double {
            if time <= sourceStart { return start }
            if time >= sourceEnd { return end }
            return start + (time - sourceStart) / rate
        }
    }
    let clocks: [Clock]
    var id: UUID { clocks[0].id }
    var start: Double { clocks[0].start }
    var end: Double { clocks[clocks.count - 1].end }
}

public struct KeyboardHintClip: Identifiable, Equatable, Sendable {
    public enum ID: Hashable, Sendable {
        case recorded(KeyboardMarker.ID)
        case timed(part: UUID, run: UUID)
    }
    public let id: ID
    public let markers: ArraySlice<KeyboardMarker>
    public let activity: KeyboardActivity
    public let edit: KeyboardHintEdit
    public let startTime: Double
    public fileprivate(set) var endTime: Double
    public fileprivate(set) var limits: ClosedRange<Double>
    fileprivate let run: KeyboardRun
    fileprivate let group: UUID?

    public var duration: Double { endTime - startTime }
    public static let minimumDuration = 0.05
    public func canSplit(at time: Double) -> Bool {
        time - startTime >= Self.minimumDuration && endTime - time >= Self.minimumDuration
    }
}

extension ProjectTimeline {
    /// A popover can outlive its clip snapshot. Muting a hint after hiding
    /// it must preserve the current visibility, including after a trim.
    public func keyboardEdit(for clip: KeyboardHintClip) -> KeyboardHintEdit? {
        switch clip.id {
        case .recorded(let marker):
            let edit = keyboardEdits?[marker] ?? KeyboardHintEdit()
            return edit.timingGroup == nil ? edit : nil
        case .timed(let id, _):
            for clock in clip.run.clocks {
                if let part = keyboardEdits?.parts?[clock.id.uuidString]?.first(where: { $0.id == id }) {
                    return part.edit
                }
            }
            return nil
        }
    }

    public mutating func setKeyboardEdit(_ edit: KeyboardHintEdit, for clip: KeyboardHintClip) {
        var edits = keyboardEdits ?? KeyboardHintEdits()
        switch clip.id {
        case .recorded:
            for marker in clip.markers { edits[marker.id] = edit }
        case let .timed(id, _):
            for clock in clip.run.clocks {
                let key = clock.id.uuidString
                guard var pieces = edits.parts?[key] else { continue }
                for i in pieces.indices where pieces[i].id == id { pieces[i].edit = edit }
                edits.parts?[key] = pieces
            }
        }
        keyboardEdits = edits.isEmpty ? nil : edits
    }

    /// A timing edit is non-destructive. The original timestamps remain
    /// available for extending the range, audio and undo.
    @discardableResult
    public mutating func adjustKeyboardClip(_ clip: KeyboardHintClip, start: Double, end: Double,
                                            splitAt cut: Double? = nil) -> KeyboardHintClip.ID? {
        guard start.isFinite, end.isFinite, start >= clip.limits.lowerBound, end <= clip.limits.upperBound,
              end > start, end - start + 1e-9 >= min(clip.duration, KeyboardHintClip.minimumDuration),
              cut != nil || start != clip.startTime || end != clip.endTime else { return nil }
        if let cut {
            guard clip.canSplit(at: cut), start == clip.startTime, end == clip.endTime else { return nil }
        }
        var edits = keyboardEdits ?? KeyboardHintEdits()
        let group = clip.group ?? UUID()
        let first: UUID
        switch clip.id {
        case .recorded:
            first = UUID()
            var replaced = KeyboardHintEdit()
            replaced.timingGroup = group
            for marker in clip.markers { edits[marker.id] = replaced }
        case let .timed(id, _):
            first = id
        }
        let last = cut == nil ? first : UUID()
        if edits.parts == nil { edits.parts = [:] }
        for clock in clip.run.clocks {
            let key = clock.id.uuidString
            var pieces = edits.parts?[key] ?? []
            pieces.removeAll { $0.id == first }
            func append(_ id: UUID, _ lower: Double, _ upper: Double) {
                let a = max(lower, clock.start), b = min(upper, clock.end)
                guard b > a else { return }
                pieces.append(KeyboardPart(id: id, group: group, activity: clip.activity,
                    start: clock.source(a), end: clock.source(b), edit: clip.edit))
            }
            append(first, start, cut ?? end)
            if let cut { append(last, cut, end) }
            edits.parts?[key] = pieces.isEmpty ? nil : pieces
        }
        keyboardEdits = edits
        return .timed(part: last, run: clip.run.id)
    }
}

/// Only a visible change breaks the animation. A cut for a later deletion
/// or a sound-only edit must not flash the plate or reset its typing phase.
public struct KeyboardHintWindow: Equatable, Sendable {
    public let activity: KeyboardActivity
    public let startTime: Double
    public fileprivate(set) var endTime: Double
}

final class KeyboardHintIndex: @unchecked Sendable {
    let clocks: [KeyboardRun]
    private let lock = NSLock()
    private var last: (edits: KeyboardHintEdits?, clips: [KeyboardHintClip], windows: [KeyboardHintWindow])?

    init(map: TimelineMap) {
        var runs: [KeyboardRun] = []
        var current: [KeyboardRun.Clock] = []
        var previous: ResolvedRecordingSegment?
        for segment in map.segments where !segment.isInserted {
            if let previous, previous.sourceID != segment.sourceID
                || abs(previous.sourceEnd - segment.sourceStart) >= 1e-7
                || abs(previous.outputEnd - segment.outputStart) >= 1e-7 {
                runs.append(.init(clocks: current))
                current = []
            }
            current.append(.init(id: segment.id, sourceStart: segment.sourceStart, sourceEnd: segment.sourceEnd,
                                 rate: segment.playbackRate, start: segment.outputStart, end: segment.outputEnd))
            previous = segment
        }
        if !current.isEmpty { runs.append(.init(clocks: current)) }
        clocks = runs
    }

    /// One immutable index per pointer track and edit snapshot. Neither
    /// preview frames nor export spans rescan the recording's keystrokes.
    func resolve(_ markers: [KeyboardMarker], _ edits: KeyboardHintEdits?)
        -> (clips: [KeyboardHintClip], windows: [KeyboardHintWindow]) {
        lock.lock()
        defer { lock.unlock() }
        if let last, last.edits == edits { return (last.clips, last.windows) }
        var clips: [KeyboardHintClip] = []
        var windows: [KeyboardHintWindow] = []
        var i = 0
        for run in clocks {
            var items: [KeyboardHintClip] = []
            let bounds = run.start...run.end
            while i < markers.count, markers[i].time < run.end {
                let start = i, marker = markers[i]
                let edit = edits?[marker.id] ?? KeyboardHintEdit()
                i += 1
                if edit.removed || edit.timingGroup != nil { continue }
                while i < markers.count, markers[i].joinsPrevious,
                      (edits?[markers[i].id] ?? KeyboardHintEdit()) == edit { i += 1 }
                items.append(.init(id: .recorded(marker.id), markers: markers[start..<i],
                    activity: marker.activity, edit: edit, startTime: marker.time, endTime: markers[i - 1].endTime,
                    limits: bounds, run: run, group: nil))
            }
            if let parts = edits?.parts {
                for clock in run.clocks {
                    for part in parts[clock.id.uuidString] ?? [] where !part.edit.removed {
                        let start = clock.output(max(clock.sourceStart, part.start))
                        let end = clock.output(min(clock.sourceEnd, part.end))
                        guard start < end else { continue }
                        items.append(.init(id: .timed(part: part.id, run: run.id), markers: [],
                            activity: part.activity, edit: part.edit, startTime: start, endTime: end,
                            limits: bounds, run: run, group: part.group))
                    }
                }
                items.sort { $0.startTime < $1.startTime }
            }
            let base = clips.count
            for item in items {
                if clips.count > base {
                    let j = clips.count - 1
                    if clips[j].id == item.id {
                        clips[j].endTime = item.endTime
                        continue
                    }
                    // Retiming the recording can move an automatic tail
                    // up against the beginning of an authored hint.
                    clips[j].endTime = min(clips[j].endTime, item.startTime)
                }
                clips.append(item)
            }
            for j in base..<clips.count {
                let lower = j > base ? clips[j - 1].endTime : run.start
                let upper = j + 1 < clips.count ? clips[j + 1].startTime : run.end
                clips[j].limits = lower...upper
                let clip = clips[j]
                guard !clip.edit.suppressesPicture, clip.duration > 0 else { continue }
                if j > base, let previous = windows.last, previous.activity == clip.activity,
                   clip.activity == .typing || (clip.group != nil && clips[j - 1].group == clip.group),
                   abs(previous.endTime - clip.startTime) < 1e-7 {
                    windows[windows.count - 1].endTime = clip.endTime
                } else {
                    windows.append(.init(activity: clip.activity, startTime: clip.startTime, endTime: clip.endTime))
                }
            }
        }
        last = (edits, clips, windows)
        return (clips, windows)
    }
}

extension ProjectPointerTrack {
    /// After a primary trim the only retained picture can be the authored
    /// tail of a hint whose original stroke is outside the recording cut.
    public func hasKeyboardActivity(edits: KeyboardHintEdits?) -> Bool {
        hasKeyboardActivity || (edits?.parts != nil && !keyboardClips(edits: edits).isEmpty)
    }

    public func keyboardClips(edits: KeyboardHintEdits?) -> [KeyboardHintClip] {
        keyboardIndex.resolve(keyboardMarkers, edits).clips
    }

    public func keyboardWindows(edits: KeyboardHintEdits?) -> [KeyboardHintWindow] {
        keyboardIndex.resolve(keyboardMarkers, edits).windows
    }
}
