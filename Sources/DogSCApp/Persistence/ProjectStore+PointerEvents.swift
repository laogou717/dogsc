import Foundation
import RecorderCore

extension ProjectStore {
    static func savePointerEvents(_ events: [PointerEventRecord], session: RecordingSession) throws {
        var fallbackEncoder: JSONEncoder?
        let fileManager = FileManager.default
        let destination = session.pointerEventsURL
        try fileManager.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let stagedURL = destination.deletingLastPathComponent().appendingPathComponent(
            ".pointer-save-\(UUID().uuidString).jsonl.tmp"
        )
        defer { try? fileManager.removeItem(at: stagedURL) }
        guard fileManager.createFile(atPath: stagedURL.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: stagedURL)
        var handleIsOpen = true
        defer {
            if handleIsOpen { try? handle.close() }
        }

        // Long recordings can contain hundreds of thousands of events. Keep a
        // bounded write buffer instead of retaining the complete JSONL file in
        // memory, and serialize directly to UTF-8 bytes to avoid 300k+ JSONEncoder
        // allocations and key-sorting passes on stop.
        let flushThreshold = 1_048_576
        var buffer = Data()
        buffer.reserveCapacity(flushThreshold + 1_024)
        for (index, event) in events.enumerated() {
            if index.isMultiple(of: 4_096) { try Task.checkCancellation() }
            if !PointerEventJSONLSerializer.append(event, to: &buffer) {
                let encoder = fallbackEncoder ?? {
                    let created = JSONEncoder()
                    created.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                    fallbackEncoder = created
                    return created
                }()
                buffer.append(try encoder.encode(event))
            }
            buffer.append(0x0A)
            if buffer.count >= flushThreshold {
                try handle.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
        }
        try Task.checkCancellation()
        try handle.synchronize()
        try handle.close()
        handleIsOpen = false

        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(
                destination,
                withItemAt: stagedURL,
                backupItemName: nil,
                options: .usingNewMetadataOnly
            )
        } else {
            try fileManager.moveItem(at: stagedURL, to: destination)
        }
    }


    static func loadPointerEvents(
        project: RecorderProject,
        session: RecordingSession
    ) throws -> [PointerEventRecord] {
        guard let relativePath = project.media?.pointerEvents?.relativePath else { return [] }
        guard let url = resolve(relativePath: relativePath, session: session) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try decodePointerEvents(at: url)
    }

    static func decodePointerEvents(at url: URL) throws -> [PointerEventRecord] {
        let data = try Data(contentsOf: url)
        guard !data.isEmpty else { return [] }
        if let records = PointerEventJSONLScanner.decode(data) { return records }

        // JSONL's previous map decoded every line through a separately allocated
        // Data value. Long recordings can contain hundreds of thousands of
        // events; assemble one JSON array buffer and decode the complete track
        // once instead of creating that many temporary objects.
        var arrayData = Data()
        arrayData.reserveCapacity(data.count + 2)
        arrayData.append(0x5B) // [
        var lineStart = data.startIndex
        var wroteElement = false
        func appendLine(endingAt lineEnd: Data.Index) {
            guard lineStart < lineEnd else { return }
            if wroteElement { arrayData.append(0x2C) } // ,
            arrayData.append(contentsOf: data[lineStart..<lineEnd])
            wroteElement = true
        }
        var index = data.startIndex
        while index < data.endIndex {
            if data[index] == 0x0A {
                appendLine(endingAt: index)
                lineStart = data.index(after: index)
            }
            index = data.index(after: index)
        }
        appendLine(endingAt: data.endIndex)
        arrayData.append(0x5D) // ]
        let decoder = JSONDecoder()
        return try decoder.decode([PointerEventRecord].self, from: arrayData)
    }
}

enum PointerEventJSONLScanner {
    static func decode(_ data: Data) -> [PointerEventRecord]? {
        data.withUnsafeBytes { raw -> [PointerEventRecord]? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return [] }
            var scanner = Scanner(pointer: base, end: base + raw.count)
            var records: [PointerEventRecord] = []
            records.reserveCapacity(raw.count / 120)
            while true {
                scanner.skipWhitespace()
                guard scanner.pointer < scanner.end else { return records }
                guard let record = scanner.record() else { return nil }
                records.append(record)
            }
        }
    }

    private struct Scanner {
        var pointer: UnsafePointer<UInt8>
        let end: UnsafePointer<UInt8>
        var cursorIDs: [String: CursorAssetID] = [:]

        mutating func skipWhitespace() {
            while pointer < end {
                switch pointer.pointee {
                case 0x20, 0x0A, 0x0D, 0x09: pointer += 1
                default: return
                }
            }
        }

        mutating func consume(_ byte: UInt8) -> Bool {
            skipWhitespace()
            guard pointer < end, pointer.pointee == byte else { return false }
            pointer += 1
            return true
        }

        mutating func isNull() -> Bool {
            skipWhitespace()
            guard end - pointer >= 4, memcmp(pointer, "null", 4) == 0 else { return false }
            pointer += 4
            return true
        }

        mutating func stringBytes() -> UnsafeBufferPointer<UInt8>? {
            guard consume(0x22) else { return nil }
            let start = pointer
            while pointer < end, pointer.pointee != 0x22 {
                guard pointer.pointee != 0x5C, pointer.pointee >= 0x20 else { return nil }
                pointer += 1
            }
            guard pointer < end else { return nil }
            defer { pointer += 1 }
            return UnsafeBufferPointer(start: start, count: pointer - start)
        }

        mutating func string() -> String? {
            stringBytes().map { String(decoding: $0, as: UTF8.self) }
        }

        mutating func number() -> Double? {
            skipWhitespace()
            let start = pointer
            scan: while pointer < end {
                switch pointer.pointee {
                case 0x30...0x39, 0x2D, 0x2B, 0x2E, 0x45, 0x65: pointer += 1
                default: break scan
                }
            }
            guard pointer > start,
                  let value = Double(String(
                    decoding: UnsafeBufferPointer(start: start, count: pointer - start),
                    as: UTF8.self
                  )),
                  value.isFinite else { return nil }
            return value
        }

        mutating func location() -> NormalizedPoint? {
            guard consume(0x7B) else { return nil }
            var x: Double?
            var y: Double?
            repeat {
                guard let key = stringBytes(), key.count == 1, consume(0x3A) else { return nil }
                switch key[0] {
                case 0x78 where x == nil: x = number()
                case 0x79 where y == nil: y = number()
                default: return nil
                }
            } while consume(0x2C)
            guard consume(0x7D), let x, let y else { return nil }
            return NormalizedPoint(x: x, y: y)
        }

        mutating func modifiers() -> [PointerModifier]? {
            if isNull() { return [] }
            guard consume(0x5B) else { return nil }
            var result: [PointerModifier] = []
            if consume(0x5D) { return result }
            repeat {
                guard let raw = string(), let modifier = PointerModifier(rawValue: raw) else { return nil }
                result.append(modifier)
            } while consume(0x2C)
            return consume(0x5D) ? result : nil
        }

        mutating func cursorAssetID() -> CursorAssetID?? {
            if isNull() { return .some(nil) }
            guard let raw = string() else { return nil }
            if let cached = cursorIDs[raw] { return cached }
            let id = CursorAssetID(rawValue: raw)
            cursorIDs[raw] = id
            return id
        }

        mutating func record() -> PointerEventRecord? {
            guard consume(0x7B) else { return nil }
            var time: Double?
            var location: NormalizedPoint?
            var kind: PointerEventKind?
            var modifiers: [PointerModifier]?
            var cursor: CursorAssetID??
            var dragging: Bool?
            var keyboardActivity: KeyboardActivity?
            repeat {
                guard let key = string(), consume(0x3A) else { return nil }
                switch key {
                case "time" where time == nil:
                    guard let value = number() else { return nil }
                    time = value
                case "location" where location == nil:
                    guard let value = self.location() else { return nil }
                    location = value
                case "kind" where kind == nil:
                    guard let value = string().flatMap(PointerEventKind.init(rawValue:)) else { return nil }
                    kind = value
                case "modifiers" where modifiers == nil:
                    guard let value = self.modifiers() else { return nil }
                    modifiers = value
                case "cursorAssetID" where cursor == nil:
                    guard let value = cursorAssetID() else { return nil }
                    cursor = .some(value)
                case "keyboardActivity" where keyboardActivity == nil:
                    guard let value = string().flatMap(KeyboardActivity.init(rawValue:)) else { return nil }
                    keyboardActivity = value
                case "isDragging" where dragging == nil:
                    skipWhitespace()
                    if end - pointer >= 4, memcmp(pointer, "true", 4) == 0 {
                        dragging = true
                        pointer += 4
                    } else if end - pointer >= 5, memcmp(pointer, "false", 5) == 0 {
                        dragging = false
                        pointer += 5
                    } else { return nil }
                default:
                    return nil
                }
            } while consume(0x2C)
            guard consume(0x7D), let time, let location, let kind else { return nil }
            return PointerEventRecord(
                time: time,
                location: location,
                kind: kind,
                modifiers: modifiers ?? [],
                cursorAssetID: cursor ?? nil,
                isDragging: dragging,
                keyboardActivity: keyboardActivity
            )
        }
    }
}

/// Fast UTF-8 JSONL serializer matching `JSONEncoder` with `.sortedKeys` and
/// `.withoutEscapingSlashes` for `PointerEventRecord`. Avoids per-event
/// dictionary sorting and temporary `Data` allocations during long stops.
enum PointerEventJSONLSerializer {
    private static let cursorPrefix = Data("{\"cursorAssetID\":\"".utf8)
    private static let dragTrue = Data("\"isDragging\":true,".utf8)
    private static let dragFalse = Data("\"isDragging\":false,".utf8)
    private static let kindPrefix = Data("\"kind\":\"".utf8)
    private static let kindToLocationX = Data("\",\"location\":{\"x\":".utf8)
    private static let locationXToY = Data(",\"y\":".utf8)
    private static let locationToModifiers = Data("},\"modifiers\":[".utf8)
    private static let modifiersToTime = Data("],\"time\":".utf8)

    private static func isSimpleJSONString(_ value: String) -> Bool {
        for byte in value.utf8 {
            if byte < 0x20 || byte == 0x22 || byte == 0x5C { return false }
        }
        return true
    }

    private static func appendNumber(_ value: Double, to buffer: inout Data) {
        // Normalize -0.0 to 0 matching JSONEncoder.
        let normalized = value == 0 ? 0.0 : value
        var text = String(normalized)
        text.withUTF8 { buffer.append(contentsOf: $0) }
    }

    static func append(_ event: PointerEventRecord, to buffer: inout Data) -> Bool {
        // Sparse keyboard markers use Codable. The fast path only emits
        // fields it understands and must never silently strip new metadata.
        guard event.keyboardActivity == nil, event.time.isFinite,
              event.location.x.isFinite,
              event.location.y.isFinite else { return false }
        let kindRaw = event.kind.rawValue
        guard isSimpleJSONString(kindRaw) else { return false }
        if let cursorRaw = event.cursorAssetID?.rawValue {
            guard isSimpleJSONString(cursorRaw) else { return false }
            buffer.append(cursorPrefix)
            var s = cursorRaw
            s.withUTF8 { buffer.append(contentsOf: $0) }
            buffer.append(0x22)
            buffer.append(0x2C)
        } else {
            buffer.append(0x7B)
        }
        if let dragging = event.isDragging { buffer.append(dragging ? dragTrue : dragFalse) }
        buffer.append(kindPrefix)
        var kindStr = kindRaw
        kindStr.withUTF8 { buffer.append(contentsOf: $0) }
        buffer.append(kindToLocationX)
        appendNumber(event.location.x, to: &buffer)
        buffer.append(locationXToY)
        appendNumber(event.location.y, to: &buffer)
        buffer.append(locationToModifiers)
        for (index, modifier) in event.modifiers.enumerated() {
            if index > 0 { buffer.append(0x2C) } // ,
            buffer.append(0x22) // "
            var modStr = modifier.rawValue
            modStr.withUTF8 { buffer.append(contentsOf: $0) }
            buffer.append(0x22) // "
        }
        buffer.append(modifiersToTime)
        appendNumber(event.time, to: &buffer)
        buffer.append(0x7D) // }
        return true
    }
}
