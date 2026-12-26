import Foundation

/// An editorial note in the source clock of a recording or a main-track
/// insert. The span, when present, is measured on the output ruler.
public struct RecordingMarker: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let sourceTime: TimeInterval
    public let number: Int
    /// Recording and inserted media have separate clocks. When both IDs
    /// are absent this is a legacy marker on the primary recording.
    public let sourceID: UUID?
    public let insertedSourceID: UUID?

    /// A range can cross source boundaries.
    public let duration: TimeInterval?
    public let name: String?

    public var resolvedSourceID: UUID { sourceID ?? RecordingSource.primaryID }

    public init(id: UUID = UUID(), sourceTime: TimeInterval, number: Int, sourceID: UUID? = nil,
                duration: TimeInterval? = nil, name: String? = nil, insertedSourceID: UUID? = nil) {
        self.id = id
        self.sourceTime = sourceTime.isFinite ? max(sourceTime, 0) : 0
        self.number = max(number, 1)
        self.sourceID = insertedSourceID == nil ? sourceID : nil
        self.insertedSourceID = insertedSourceID
        self.duration = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let text = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.name = text.isEmpty ? nil : text
    }
}
