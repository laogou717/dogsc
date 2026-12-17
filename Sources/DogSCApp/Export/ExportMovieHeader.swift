import Darwin
import Foundation

/// Fast start for our own flat AVAssetWriter files. Keep the complete writer
/// output until the new copy is closed. A different container layout, a full
/// volume or an unsupported filesystem can still deliver the original movie.
enum ExportMovieHeader {
    private enum LayoutError: Error { case unsupported }

    /// Only accept the writer's single, self-contained audio/video sample
    /// tables. Metadata with unknown file offsets must not be relocated.
    private static func relocate(_ bytes: UnsafeMutableRawBufferPointer,
                                 media: Range<UInt64>) throws {
        func number(_ offset: Int) -> UInt32 {
            UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
        }
        func adjust(_ box: Range<Int>, wide: Bool) throws {
            let step = wide ? 8 : 4
            guard box.count >= 12, number(box.lowerBound) == 0,
                  Int(number(box.lowerBound + 4)) * step == box.count - 8 else {
                throw LayoutError.unsupported
            }
            var previous: UInt64 = 0
            for i in stride(from: box.lowerBound + 8, to: box.upperBound, by: step) {
                let old = wide ? UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: i, as: UInt64.self))
                               : UInt64(number(i))
                guard media.contains(old), old > previous else { throw LayoutError.unsupported }
                previous = old
                let new = old + UInt64(bytes.count)
                if wide {
                    bytes.storeBytes(of: new.bigEndian, toByteOffset: i, as: UInt64.self)
                } else {
                    guard let value = UInt32(exactly: new) else { throw LayoutError.unsupported }
                    bytes.storeBytes(of: value.bigEndian, toByteOffset: i, as: UInt32.self)
                }
            }
        }
        // Each track must have exactly one chunk-offset table. Restrict
        // descent to the known parent-child pairs, even for malformed sizes.
        func visit(_ range: Range<Int>, parent: String) throws -> Int {
            var i = range.lowerBound, tables = 0
            while i < range.upperBound {
                guard range.upperBound - i >= 8 else { throw LayoutError.unsupported }
                let size = Int(number(i))
                guard size >= 8, size <= range.upperBound - i else { throw LayoutError.unsupported }
                let tag = String(decoding: bytes[(i + 4)..<(i + 8)], as: UTF8.self)
                let payload = (i + 8)..<(i + size)
                switch (parent, tag) {
                case ("moov", "trak"), ("trak", "mdia"), ("mdia", "minf"), ("minf", "stbl"):
                    guard try visit(payload, parent: tag) == 1 else { throw LayoutError.unsupported }
                    tables += 1
                case ("stbl", "stco"), ("stbl", "co64"):
                    try adjust(payload, wide: tag == "co64")
                    tables += 1
                case ("moov", "mvhd"), ("trak", "tkhd"), ("trak", "edts"),
                     ("mdia", "mdhd"), ("mdia", "hdlr"), ("minf", "vmhd"), ("minf", "smhd"), ("minf", "dinf"),
                     ("stbl", "stsd"), ("stbl", "stts"), ("stbl", "ctts"), ("stbl", "stss"),
                     ("stbl", "sdtp"), ("stbl", "stsc"), ("stbl", "stsz"), ("stbl", "sgpd"), ("stbl", "sbgp"):
                    break
                default: throw LayoutError.unsupported
                }
                i += size
            }
            return tables
        }
        guard number(0) == bytes.count, String(decoding: bytes[4..<8], as: UTF8.self) == "moov",
              try (1...2).contains(visit(8..<bytes.count, parent: "moov")) else { throw LayoutError.unsupported }
    }

    /// Called only on an unpublished file. No bytes of a user's destination
    /// or a prepared movie that might still be leased are changed in place.
    static func placeFirst(in url: URL, pacer: ExportPreparationPacer? = nil) async throws -> Bool {
        try Task.checkCancellation()
        let source = try FileHandle(forReadingFrom: url)
        defer { try? source.close() }
        let size = try source.seekToEnd()
        guard size >= 32, size <= UInt64(Int.max) else { return false }
        func header(at offset: UInt64, named tag: String) throws -> (size: UInt64, header: UInt64)? {
            try source.seek(toOffset: offset)
            guard let box = try source.read(upToCount: 16), box.count == 16,
                  String(decoding: box[4..<8], as: UTF8.self) == tag else { return nil }
            let short = box.prefix(4).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            return short == 1 ? (box.suffix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }, 16) : (short, 8)
        }
        guard let brand = try header(at: 0, named: "ftyp"), (16...4096).contains(brand.size),
              brand.size <= size - 16, let data = try header(at: brand.size, named: "mdat"),
              data.size > data.header, data.size <= size - brand.size else { return false }
        let start = brand.size + data.size, length = size - start
        guard (16...(32 * 1024 * 1024)).contains(length) else { return false }
        try source.seek(toOffset: start)
        guard var index = try source.read(upToCount: Int(length)), index.count == length else { return false }
        do {
            try index.withUnsafeMutableBytes { try relocate($0, media: (brand.size + data.header)..<start) }
        } catch LayoutError.unsupported { return false }

        let temp = url.deletingLastPathComponent().appendingPathComponent(".dogsc-\(UUID().uuidString).tmp")
        var attributes = stat()
        guard fstat(source.fileDescriptor, &attributes) == 0 else { return false }
        let fd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, attributes.st_mode & 0o666)
        guard fd >= 0 else { return false }
        let target = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        try source.seek(toOffset: 0)
        guard let prefix = try source.read(upToCount: Int(brand.size)), prefix.count == brand.size else { return false }
        try target.write(contentsOf: prefix)
        try target.write(contentsOf: index)
        var remaining = data.size
        while remaining > 0 {
            try await pacer?.waitForBudget()
            try Task.checkCancellation()
            try autoreleasepool {
                guard let chunk = try source.read(upToCount: Int(min(remaining, 4 * 1024 * 1024))), !chunk.isEmpty else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                try target.write(contentsOf: chunk)
                remaining -= UInt64(chunk.count)
            }
        }
        guard try target.offset() == size else { return false }
        try target.close()
        try Task.checkCancellation()
        return rename(temp.path, url.path) == 0
    }
}
