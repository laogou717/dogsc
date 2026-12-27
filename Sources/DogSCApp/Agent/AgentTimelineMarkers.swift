import Foundation
import RecorderCore

extension AgentTimelineAccess {
    /// A mark owns a source anchor, but AI edits use the same output seconds
    /// and the same segment occurrences as the ruler. Never expose trimmed
    /// marks as actionable notes, or use a recording's time as program time.
    static func markerRows(_ project: RecorderProject, map: TimelineMap?) -> [[String: Any]] {
        guard let map else { return [] }
        return EditorRecordingMarker.mapped(project.recordingMarkers, in: map).map { item in
            var row = markerRow(item)
            // A previous pass may have placed an overlay at this occurrence.
            // Matching bounds are evidence to inspect, never proof of completion.
            if hasNote(item.marker), item.outputEnd > item.outputTime {
                let tolerance = 1.0 / 120_000
                let ids = project.timeline.animationClips.compactMap { clip -> String? in
                    guard abs(clip.timing.startTime - item.outputTime) <= tolerance,
                          abs(clip.timing.endTime - item.outputEnd) <= tolerance else { return nil }
                    return clip.id.uuidString
                }
                if !ids.isEmpty { row["sameRangeMotionIDs"] = ids }
            }
            return row
        }
    }

    // Keep the localized display label for older clients. It may be generated
    // by the ruler and must not be mistaken for a note written by the editor.
    private static func hasNote(_ marker: RecordingMarker) -> Bool {
        marker.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private static func markerRow(_ item: EditorRecordingMarker) -> [String: Any] {
        ["id": item.marker.id.uuidString, "number": item.marker.number, "name": item.label,
         "hasNote": hasNote(item.marker),
         "type": item.marker.duration == nil ? "point" : "range",
         "segmentID": item.segmentID.uuidString, "start": item.outputTime, "end": item.outputEnd]
    }

    static func markerObjects(_ project: RecorderProject, map: TimelineMap,
                              ids: Set<UUID>?) -> [[String: Any]] {
        let markers = project.recordingMarkers.filter { ids?.contains($0.id) ?? true }
        let visible = EditorRecordingMarker.mapped(markers, in: map)
        let uses = Dictionary(grouping: visible, by: \.marker.id)
        return markers.compactMap { marker in
            guard let items = uses[marker.id], let first = items.first else { return nil }
            let times: [[String: Any]] = items.map {
                ["segmentID": $0.segmentID.uuidString, "start": $0.outputTime, "end": $0.outputEnd]
            }
            let value: [String: Any] = ["number": marker.number, "name": first.label,
                "hasNote": hasNote(marker),
                "type": marker.duration == nil ? "point" : "range", "occurrences": times]
            return ["id": marker.id.uuidString, "kind": "marker", "value": value]
        }
    }

    @MainActor
    static func addMarker(_ parameters: [String: Any], to store: EditorStore,
                          durations: [UUID: Double]) throws -> [String: Any] {
        func seconds(_ field: String) throws -> Double {
            guard let n = parameters[field] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  n.doubleValue.isFinite else { throw AccessError(message: "\(field) must be a number in output seconds.") }
            return n.doubleValue
        }
        guard Set(parameters.keys).isSubset(of: ["start", "end", "name", "revision"]) else {
            throw AccessError(message: "Use start, optional end, name and revision for a marker.")
        }
        guard parameters["name"] == nil || parameters["name"] is String else {
            throw AccessError(message: "Marker name must be a string.")
        }
        let name = (parameters["name"] as? String)?.components(separatedBy: .newlines).joined(separator: " ")
        let start = try seconds("start")
        let end = try parameters["end"].map { _ in try seconds("end") }
        var project = store.project
        let map = try TimelineMap(sourceSequence: project.timeline.sourceSequence, sourceDurations: durations)
        guard start >= 0, start < map.outputDuration, let segment = map.segment(atOutputTime: start) else {
            throw AccessError(message: "Marker start must fall on a visible main-track segment.")
        }
        if let end, end <= start || end > map.outputDuration {
            throw AccessError(message: "Use end > start within the output duration, or omit end for a point.")
        }
        let frame = 1 / Double(max(1, project.captureFrameRate(for: segment.sourceID).rawValue))
        let marks = EditorRecordingMarker.mapped(project.recordingMarkers, in: map)
        guard let target = RecordingMarkerTarget(map: map, at: start, frameDuration: frame, marks: marks) else {
            throw AccessError(message: "No main-track segment at the requested time.")
        }
        var marker = target.newMarker(in: project, duration: end.map { $0 - start }, name: name)
        if let id = target.current, let existing = marks.first(where: { $0.marker.id == id && $0.segmentID == segment.id }) {
            // An exact retry may arrive after a client timeout. Never use
            // toggle here: a second add must not delete or replace a note.
            guard existing.marker.name == marker.name, (existing.marker.duration == nil) == (end == nil),
                  abs(existing.outputEnd - (end ?? start)) < 0.000_001 else {
                throw AccessError(message: "A different marker already occupies this frame. Read timeline_get. No marker was changed.")
            }
            marker = existing.marker
        } else {
            project.recordingMarkers.append(marker)
        }
        let occurrences = EditorRecordingMarker.mapped([marker], in: map)
        guard let item = occurrences.first(where: { $0.segmentID == segment.id }) else {
            throw AccessError(message: "Could not map that marker to the visible timeline.")
        }
        let result: [String: Any] = ["marker": markerRow(item), "occurrences": occurrences.map(markerRow),
            "added": target.current == nil, "revision": try revision(project)]
        if target.current == nil {
            try store.replaceProject(with: project, actionName: appLocalized("AI 添加标记"))
        }
        return result
    }
}
